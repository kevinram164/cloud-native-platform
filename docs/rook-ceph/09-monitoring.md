# Phase 8 — Monitoring và alerting cho Rook-Ceph

> Trạng thái: **đã triển khai, đóng** (2026-12-19). Tiêu chí 1–3, 5 đạt; tiêu chí 4 (tin Telegram FIRING/RESOLVED) chưa xác nhận khi đóng.
> Tiền đề: Phase 7 hoàn tất, Ceph `HEALTH_OK`, ServiceMonitor `rook-ceph-mgr` / `rook-ceph-exporter` đã `up` (Phase 5).

## 1. WHY

Phase 5 đã có **metric** (MGR `:9283`, ceph-exporter `:9926`) và dashboard Ceph tại `npd-ceph.co`, nhưng **chưa ai được báo** khi Ceph hỏng. Phase 7 cho thấy những gì cần báo:

- Mất 1 storage node → cluster vẫn chạy với 2/3 bản sao. Nếu không ai biết, node thứ hai hỏng sẽ **dừng I/O** (`min_size 2`).
- Lệch giờ 56–72 ms giữa các MON (đã xảy ra 2026-12-19) chỉ được phát hiện khi đọc `ceph status` bằng tay.
- Cluster nhỏ (3 × 150 GiB, size 3 → ~150 GiB dùng được, không có host dự phòng): đầy đĩa là sự cố mất ghi, phải cảnh báo sớm.

## 2. WHAT

Dùng lại **kube-prometheus-stack hiện có** (không dựng Prometheus thứ hai). Prometheus nhận mọi `PrometheusRule` trong cluster (`ruleSelectorNilUsesHelmValues: false`), Grafana sidecar nạp mọi ConfigMap `grafana_dashboard=1` ở mọi namespace, Alertmanager đã route mặc định → Telegram + AIOps webhook.

| Thành phần | Nguồn | Nơi khai báo |
|------------|-------|--------------|
| 83 alert chuẩn của Ceph (`prometheus-ceph-rules`; upstream 89, tắt 6) | chart `rook-ceph-cluster` v1.21.4 (`prometheus/localrules.yaml`, gốc từ ceph-mixin) | `values-rook-ceph-cluster.yaml` → `monitoring.createPrometheusRules: true` |
| 11 alert riêng của nền tảng (`npd-ceph-alerts`) | tự viết | `manifests/rook-ceph/monitoring/rules-ceph-platform.yaml` |
| 5 dashboard Grafana (thư mục **Ceph**) | ceph-mixin tag `v20.2.4`, giữ nguyên | `manifests/rook-ceph/monitoring/dashboards/` |
| Application `storage-rook-ceph-monitoring` (wave 15, project `storage`, sync tay) | — | `argocd/applications/storage/50-rook-ceph-monitoring.yaml` |

Không làm trong Phase 8: sửa Alertmanager route (dùng route mặc định), nhúng Grafana vào Ceph Dashboard, dashboard RBD theo image (`rbd_stats_pools`), alert CephFS/RGW (không triển khai).

### 2.1 Điều chỉnh rule chuẩn của Rook

| Rule | Thay đổi | Lý do |
|------|----------|-------|
| `CephOSDDownHigh` | thêm `for: 3m` | Upstream không có `for`, ngưỡng ≥ 10% OSD down. Với 3 OSD, 1 pod OSD restart (~70 s ở C3) = 33% → báo `critical` ngay |
| Nhóm `nodes` (6 rule: `CephNodeRootFilesystemFull`, `…PacketDrops`, `…PacketErrors`, `…BondDegraded`, `CephNodeDiskspaceWarning`, `CephNodeInconsistentMTU`) | tắt | Áp cho **mọi** node của cluster (không chỉ node Ceph), trùng alert node của kube-prometheus-stack; MTU khác nhau giữa interface Cilium là bình thường |

Các nhóm `mds`, `rbdmirror`, `nvmeof`, `hardware`, `certmgr` giữ nguyên: không có metric tương ứng nên không bao giờ bắn.

### 2.2 Alert riêng (`npd-ceph-alerts`)

Nhãn giống các rule hiện có (`team: infra`, `namespace`, `deployment`/`pod` khi xác định được) để Telegram/AIOps hiển thị đúng.

| Alert | Điều kiện | Mức | Lý do chọn ngưỡng |
|-------|-----------|-----|-------------------|
| `CephOSDUsageHigh` | OSD dùng > 70%, 30m | warning | Ceph tự báo nearfull 85%, chặn ghi 95%; không có host dự phòng nên cần thời gian mua/thêm đĩa |
| `CephOSDUsageCritical` | OSD dùng > 80%, 10m | critical | Còn ~5% trước nearfull |
| `CephOSDCommitLatencyHigh` | commit latency > 100 ms, 10m | warning | Baseline Phase 7: qd1 2.15 ms, qd32 p99 24 ms |
| `CephMgrMetricsDown` | không target MGR nào `up`, 3m | critical | `PrometheusJobMissing` của Rook chỉ bắt khi job biến mất, không bắt target down |
| `CephHostClockUnsynchronised` | kernel storage node báo chưa đồng bộ NTP (`node_timex_sync_status` = 0) liên tục 15m | warning | Bắt nguyên nhân (chrony mất nguồn giờ) trước khi thành lệch giờ; độ lệch thực giữa MON do `CephMonClockSkew` (Ceph, 50 ms) bắt. Không dùng `node_timex_offset_seconds`: chrony không dùng PLL kernel nên giá trị luôn 0 (đo 2026-12-19) |
| `CephPVCPending` | PVC StorageClass `ceph-rbd*` Pending, 5m | warning | Provision lỗi |
| `CephCSIPluginUnavailable` | nodeplugin DaemonSet thiếu pod hoặc ctrlplugin 0 replica, 10m | warning | Volume đang mount không ảnh hưởng (C4), nhưng PVC mới sẽ lỗi |
| `CephDaemonOOMKilled` | container `rook-ceph` restart vì OOMKilled trong 15m | warning | Giới hạn RAM theo `03-resource-sizing.md` |
| `CephStorageNodeForeignPod` | pod không thuộc `rook-ceph` và không phải DaemonSet chạy trên `npd-storage*`, 10m | warning | Rủi ro đã ghi ở `04-node-scheduling.md` |
| `CephStorageNodeMemoryHigh` | RAM storage node > 85%, 15m | warning | OSD dễ bị OOM |
| `CephStorageNodeRootDiskLow` | `/` storage node còn < 35%, 15m | warning | MON store nằm trong `/var/lib/rook` trên `/`; Ceph báo `MON_DISK_LOW` ở 30%, dừng MON ở 5% |

### 2.3 Dashboard

| Dashboard | Dùng để |
|-----------|---------|
| Ceph Cluster - Advanced | Tổng quan: health, dung lượng, IOPS/throughput, PG, recovery |
| OSD Overview | So sánh latency/IOPS giữa các OSD, phát hiện OSD chậm |
| OSD device details | Chi tiết 1 OSD |
| Ceph Pools Overview | Dung lượng, IOPS theo pool |
| Ceph Pool Details | Chi tiết 1 pool |

Cùng lý do, hàng "Physical Device …" trong **OSD device details** và có thể vài panel host trong **Ceph Cluster - Advanced** trống (đã thấy 2026-12-19) — giới hạn đã biết, dùng dashboard Node Exporter cho disk của node. Hàng "OSD Performance" vẫn có dữ liệu.

Không lấy `hosts-overview` / `host-details`: chúng nối metric Ceph với node-exporter theo `instance` = hostname, còn ở đây `instance` là `IP:9100` → panel trống. Xem node bằng dashboard "Node Exporter" có sẵn của kube-prometheus-stack.

## 3. HOW

### Bước 0 — Tiền kiểm (read-only)

```bash
TOOLS="kubectl -n rook-ceph exec deploy/rook-ceph-tools --"
$TOOLS ceph status | sed -n '1,16p'                     # HEALTH_OK
kubectl get prometheusrule -A | grep -Ei 'ceph|rook'     # chưa có
kubectl -n monitoring get prometheus kube-prometheus-stack-prometheus \
  -o jsonpath='ruleSelector={.spec.ruleSelector} ruleNamespaceSelector={.spec.ruleNamespaceSelector}{"\n"}'
# Kỳ vọng: cả hai {} (nhận mọi rule ở mọi namespace)

kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090 >/dev/null 2>&1 &
q() { curl -s localhost:9090/api/v1/query --data-urlencode "query=$1" | jq -c '.data.result[] | [.metric, .value[1]]'; }
q 'ceph_health_status'
q 'ceph_osd_stat_bytes_used / ceph_osd_stat_bytes'
q 'ceph_osd_commit_latency_ms'
q 'node_timex_sync_status * on (instance) group_left (nodename) node_uname_info{nodename=~"npd-storage.*"}'   # 1 = synced
q 'kube_persistentvolumeclaim_info{storageclass=~"ceph-rbd.*"}'
q 'kube_daemonset_status_number_unavailable{namespace="rook-ceph"}'
q 'kube_pod_info{node=~"npd-storage.*", namespace!="rook-ceph"} unless on (namespace, pod) kube_pod_owner{owner_kind="DaemonSet"}'
```

Mọi query trả dữ liệu (riêng PVC `ceph-rbd*` và query pod lạ được phép rỗng). Query trả rỗng bất thường → metric khác tên/nhãn → sửa rule trước khi sync.

### Bước 1 — Rule chuẩn của Rook (app `storage-rook-ceph-cluster`)

Không có `argocd` CLI trên `npd-master` → xem diff bằng Argo UI (App Diff) hoặc kubectl. Sau khi commit/push:

```bash
oos() { kubectl -n argocd get application "$1" -o jsonpath='{.status.sync.status} {.status.sync.revision}{.status.sync.revisions}{"\n"}{range .status.resources[?(@.status!="Synced")]}  {.status} {.kind}/{.namespace}/{.name}{"\n"}{end}'; }
kubectl -n argocd annotate application storage-rook-ceph-cluster argocd.argoproj.io/refresh=normal --overwrite
sleep 10; oos storage-rook-ceph-cluster
```

Danh sách **chỉ** được có `OutOfSync PrometheusRule/rook-ceph/prometheus-ceph-rules`. Có thay đổi khác (CephCluster, Ingress…) → dừng, báo lại.

Sync bằng Argo UI (Sync → Synchronize) hoặc:

```bash
kubectl -n argocd patch application storage-rook-ceph-cluster --type merge \
  -p '{"operation":{"initiatedBy":{"username":"sysadmin"},"sync":{"syncStrategy":{"hook":{}}}}}'
sleep 20; oos storage-rook-ceph-cluster
kubectl -n rook-ceph get prometheusrule prometheus-ceph-rules
```

### Bước 2 — Rule riêng + dashboard (app mới)

```bash
kubectl apply -f phase9-gitops-platform/environments/dev-k8s/argocd/applications/storage/50-rook-ceph-monitoring.yaml
sleep 10; oos storage-rook-ceph-monitoring    # OutOfSync: 1 PrometheusRule + 5 ConfigMap, tất cả trong rook-ceph
kubectl -n argocd patch application storage-rook-ceph-monitoring --type merge \
  -p '{"operation":{"initiatedBy":{"username":"sysadmin"},"sync":{"syncStrategy":{"hook":{}}}}}'
sleep 20; oos storage-rook-ceph-monitoring    # Synced
kubectl -n rook-ceph get cm -l grafana_dashboard=1     # 5 ConfigMap
kubectl -n rook-ceph get prometheusrule                # prometheus-ceph-rules + npd-ceph-alerts
```

Prometheus Operator có admission webhook kiểm tra cú pháp PromQL: rule sai sẽ bị từ chối ngay lúc sync.

### Bước 3 — Nghiệm thu

```bash
# Rule đã nạp, không lỗi đánh giá
curl -s localhost:9090/api/v1/rules | jq -r '.data.groups[] | select(.file | test("rook-ceph")) | "\(.name) \(.rules | length)"'
curl -s localhost:9090/api/v1/rules | jq -r '.data.groups[].rules[] | select(.health != "ok") | "\(.name) \(.lastError)"'   # rỗng
# Alert Ceph đang firing/pending (kỳ vọng rỗng khi HEALTH_OK)
curl -s localhost:9090/api/v1/alerts | jq -r '.data.alerts[] | select(.labels.alertname | test("^Ceph|^Prometheus")) | "\(.state) \(.labels.alertname)"'
```

Grafana `https://npd-grafana.co` → thư mục **Ceph** có 5 dashboard, chọn `cluster = rook-ceph`, panel có dữ liệu (sidecar quét lại định kỳ vì `skipReload: true`, có thể chậm vài phút).

### Bước 4 — Kiểm thử đường báo (Telegram/AIOps)

Không làm hỏng Ceph. Dùng PVC có `selector` — provisioner động từ chối PVC có selector nên PVC sẽ `Pending` mãi:

```bash
kubectl create ns ceph-alert-test
cat <<EOF | kubectl -n ceph-alert-test apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: pending-test }
spec:
  storageClassName: ceph-rbd-test
  accessModes: [ReadWriteOnce]
  resources: { requests: { storage: 1Gi } }
  selector: { matchLabels: { never: match } }
EOF
# Sau ~5–6 phút: CephPVCPending firing → tin Telegram [FIRING:1] CephPVCPending
kubectl delete ns ceph-alert-test      # → tin [RESOLVED]
```

## 4. Tiêu chí chấp nhận

1. `prometheus-ceph-rules` (83 alert: 89 upstream trừ 6 rule nhóm `nodes`) và `npd-ceph-alerts` (11 alert) nạp vào Prometheus, không rule nào `health != ok`.
2. Khi `HEALTH_OK`: không alert Ceph nào firing.
3. 5 dashboard Ceph hiển thị dữ liệu thật.
4. Kiểm thử bước 4: nhận được cả tin FIRING và RESOLVED trên Telegram.
5. Không thay đổi Alertmanager, kube-prometheus-stack, hay app `observability-monitoring-config`.

## 5. Vận hành

- **Bảo trì có kế hoạch** (tắt/reboot storage node, như C5): tạo silence trên `npd-alertmanager.co` cho `alertname=~"Ceph.*"` trong khoảng thời gian bảo trì, đặt `ceph osd set noout`, và giữ node tắt < 5 phút. `CephHealthWarning` bắn sau 15 phút `HEALTH_WARN`.
- **`CephDaemonCrash`** (critical) giữ bắn cho tới khi crash được xác nhận: đọc `ceph crash ls` / `ceph crash info <id>`, xử lý, rồi `ceph crash archive <id>`.
- **Nâng cấp Ceph**: cập nhật dashboard ceph-mixin theo tag mới (`monitoring/ceph-mixin/dashboards_out`), rule do chart Rook tự cập nhật.

## 6. Rollback

| Thay đổi | Rollback |
|----------|----------|
| Rule chuẩn Rook | `createPrometheusRules: false` → commit → sync `storage-rook-ceph-cluster` (Rook chart xoá PrometheusRule) |
| Rule riêng + dashboard | Argo UI → Delete (Foreground) app `storage-rook-ceph-monitoring`, hoặc `kubectl -n rook-ceph delete prometheusrule npd-ceph-alerts; kubectl -n rook-ceph delete cm -l grafana_dashboard=1` rồi xoá Application |

Không đụng dữ liệu Ceph; rollback không ảnh hưởng I/O.

## 7. Rủi ro

| Rủi ro | Mức | Giảm thiểu |
|--------|-----|------------|
| Báo động nhiều khi bảo trì / lần đầu bật (ví dụ `CephPGNotDeepScrubbed` nếu deep-scrub chưa chạy đủ chu kỳ) | Trung bình | Bước 3 xem alert pending trước khi coi là xong; silence khi bảo trì; tinh chỉnh qua `prometheusRuleOverrides` |
| Rule Rook không có nhãn `team`/`namespace` → Telegram không hiện `ns`, AIOps thiếu topology | Thấp | Chấp nhận; route mặc định vẫn gửi Telegram + AIOps. Nếu cần, thêm nhãn qua `prometheusRuleOverrides` cho từng alert quan trọng |
| Dashboard ceph-mixin lệch metric khi nâng cấp Ceph | Thấp | Cập nhật dashboard cùng `cephImage.tag` |
| Prometheus lưu trên NFS: nếu NFS sập, alert Ceph cũng mất | Trung bình | Đã có `NfsServerDown`; ghi nhận, xử lý ở Phase 10 khi cân nhắc chuyển PVC Prometheus |
