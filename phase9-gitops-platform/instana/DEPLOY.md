# Instana TechZone — cutover
#
# UI: https://instana.apps.itz-tdl40p.infra01-lb.dal14.techzone.ibm.com/
# OTLP: otlp-grpc.instana.apps.itz-tdl40p.infra01-lb.dal14.techzone.ibm.com:443
# clusterName: ocp01
#
# A) Shared collector (observability) — APM apps → Coroot + Instana OTLP
# B) Instana OTel Collector (IDOT) — K8s infra — cài bằng **Helm + key từ ESO**
#    (không Argo: multi-source không inject instanaKey vào helm template)

## 0. Vault → ESO (một lần)

```bash
oc exec -it vault-0 -n vault -- sh
# trong pod:
export VAULT_ADDR=http://127.0.0.1:8200
export VAULT_TOKEN='...'   # lab token
vault kv put secret/platform/instana key='<INSTANA_KEY_FROM_UI>'
exit

oc apply -f phase9-gitops-platform/instana/externalsecret-otlp-credentials.yaml
oc -n observability get secret instana-otlp-credentials
```

## 1. App APM — shared OTEL collector

Values: `observability/values-otel-collector-k3d.yaml` (export `otlp/instana` → TechZone).

Secret `observability/instana-otlp-credentials` → env `INSTANA_KEY` trên collector.
Sync Argo `observability-otel-collector`, rồi restart nếu cần:

```bash
oc -n observability rollout restart deploy/opentelemetry-collector
oc -n observability set env deploy/opentelemetry-collector --list | grep INSTANA
```

## 2. K8s infra — IDOT (Helm, key từ ESO)

```bash
# Xóa Argo app đang ComparisonError (nếu còn)
oc -n argocd delete app observability-instana-otel-collector --wait=false

chmod +x phase9-gitops-platform/instana/scripts/install-idot.sh
./phase9-gitops-platform/instana/scripts/install-idot.sh

oc -n instana-otel-collector get ds,sts,pods
```

Script lấy key từ `secret/instana-otlp-credentials` (ESO ← Vault), `--set instanaKey=...`.
**Không** ghi key vào `values-idot-ocp.yaml`.

## 2b. Host agent sensors (npd-k8s / kubeadm)

Redis / Postgres / RabbitMQ / Jenkins credentials + Strimzi `/tmp` 64Mi (Instana JVM attach):

```bash
# 1) Push cloud-native-platform → Argo sync infra-strimzi + infra-kafka
# 2) Sensor config (Rabbit/Jenkins từ Vault; Redis/PG theo values lab)
#    Script cũng GRANT CONNECT trên fineract_default + fineract_tenants cho role banking
#    → Instana Infrastructure thấy metrics DB Fineract (cùng postgres-ha).
#    Trace SQL E2E vẫn từ OTel JDBC trên fineract-server (không cần sensor).
VAULT_TOKEN=<token> \
  bash phase9-gitops-platform/environments/dev-k8s/scripts/instana-apply-sensor-credentials.sh

kubectl -n kafka exec deploy/strimzi-cluster-operator -- df -h /tmp   # expect ≥64Mi
```

## 2c. App APM → Instana (npd: banking / shop / movie)

Collector dual-export: **Elastic APM + Instana host agent**
(`instana-agent.instana-agent:4317`). Không dùng `otlp-grpc.instana.apps…`
trực tiếp — npd CoreDNS thường `no such host` với hostname TechZone OTLP.

Apps đã trỏ `opentelemetry-collector.observability:4317` — không đổi từng service.

```bash
# Push git values-otel-collector → Argo sync observability-otel-collector
kubectl -n argocd annotate application observability-otel-collector \
  argocd.argoproj.io/refresh=hard --overwrite
# hoặc:
kubectl -n observability rollout restart deploy/opentelemetry-collector

# Agent phải expose OTLP gRPC :4317
kubectl -n instana-agent get svc
kubectl -n observability logs deploy/opentelemetry-collector --tail=50 | grep -iE 'instana|Export|error|no such'

# Smoke: collector → agent
kubectl -n observability exec deploy/opentelemetry-collector -- \
  wget -qO- --timeout=3 http://instana-agent.instana-agent.svc.cluster.local:4317 2>&1 | head -5 || true
```

Application Perspective: `Dest Kubernetes Namespace` = `npd-banking` /
`npd-shop` / `npd-movie` (có thể giữ zone `horizone-vn` nếu trace đi qua agent).
Hoặc `Call technology = OpenTelemetry`.
## 3. Verify Instana UI

1. Infrastructure → zone **horizone-vn** (hosts)
2. Applications → OpenTelemetry / namespace npd-*
3. Filter: Call technology = OpenTelemetry

## Ghi chú

- Browser "Not secure" → shared collector dùng `tls.insecure_skip_verify: true`
- Host agent: xem **[TROUBLESHOOTING-HOST-AGENT.md](./TROUBLESHOOTING-HOST-AGENT.md)** (timeout 1443, 404 NR trên :443, sửa Core `acceptors.agent.port`)
- **Logs + trace.id (INFO/WARN/ERROR → Instana):** xem **[LOGS-TO-INSTANA.md](./LOGS-TO-INSTANA.md)** (triển khai, khi nào sửa code, Java agent vs OTel)
- **ALPN / Not Monitoring:** nếu log có `missing selected ALPN property` → LB TechZone
  không negotiate HTTP/2 cho gRPC. Set `GRPC_ENFORCE_ALPN_ENABLED=false` trên DS/STS
  (đã có trong `values-idot-ocp.yaml`) rồi `helm upgrade` lại.
