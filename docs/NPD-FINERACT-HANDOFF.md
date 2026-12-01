# NPD Fineract — Session handoff (2026-11-30)

Tài liệu chuyển máy / tiếp tục việc lab Fineract trên NPD k8s.  
Đọc cùng: `npd-fineract/deploy/dev-k8s/README.md`, `npd-fineract/scripts/ecosystem/README.md`,  
**[FINERACT-MODULES-LOGIC.md](./FINERACT-MODULES-LOGIC.md)** (logic từng module + sơ đồ Mermaid).

---

## 1. Repos & nhánh

| Repo | Branch | Remote | Vai trò |
|------|--------|--------|---------|
| **npd-fineract** | `dev-k8s` | `kevinram164/npd-fineract` | API Fineract + chart + ecosystem scripts |
| **npd-fineract-web-ui** | (GitOps) | UI Mifos | Web app |
| **cloud-native-platform** | `main` | `kevinram164/cloud-native-platform` | GitOps platform, monitoring, f5-lb, alerts |
| **banking-demo** | — | tham chiếu log/transfer style | Synthetic banking |

Workspace local thường: `~/OCP` hoặc `C:\Users\Admin\Desktop\OCP`.

**HEAD app (đã push lúc handoff):** `b7c4c951fa` trên `dev-k8s`  
*(Log business transfer trong Java — cần Jenkins build + Argo sync image mới mới thấy trên pod.)*

---

## 2. Hosts / topology (đừng nhầm DNS)

| Mục | Giá trị đúng |
|-----|----------------|
| Namespace | `npd-fineract` |
| API host | **`https://npd-fineract.co`** |
| UI host | **`https://npd-mifos.co`** |
| LB / hosts IP | `10.100.1.100` |
| Ingress class | `haproxy` |
| Ingress hosts trong cluster | `npd-fineract.co`, `npd-mifos.co` |
| Postgres | Platform `postgres-ha` (không Postgres trong chart) |

**Sai:** `fineract.apps.ocp.local` → DNS SERVFAIL / curl `000`. Không dùng host này.

`/etc/hosts` (master + bot + máy client):

```text
10.100.1.100 npd-fineract.co npd-mifos.co
```

Health:

```bash
curl -sk -o /dev/null -w '%{http_code}\n' \
  https://npd-fineract.co/fineract-provider/actuator/health
# kỳ vọng 200
```

ClusterIP bypass Ingress (khi nghi LB):

```bash
SVC=$(kubectl -n npd-fineract get svc fineract-server -o jsonpath='{.spec.clusterIP}')
curl -s -o /dev/null -w '%{http_code}\n' \
  http://$SVC:8080/fineract-provider/actuator/health
```

Login lab UI: `mifos` / `password`, tenant `default`.

---

## 3. Hai máy vận hành

| Máy | Việc |
|-----|------|
| **npd-master** | `kubectl`, Argo, restart deploy, xem pod log, Ingress |
| **bot** (`sysadmin@bot`) | Synthetic ecosystem cron + venv — **không** chạy volume trên master |

Ecosystem install root: `/home/sysadmin/npd-fineract-ecosystem/`  
Repo clone trên bot: `~/npd-fineract` (branch `dev-k8s`).

Scripts **chạy từ** `~/npd-fineract-ecosystem/bin/` (copy bởi `install.sh`), **không** chạy `python` trực tiếp từ cwd lung tung.

```bash
# Đúng
cd ~/npd-fineract-ecosystem
./bin/run-job.sh volume

# Sai thường gặp
source .venv/bin/activate   # không có — venv tên là venv/
python job_volume_txn.py    # python không có; script nằm ở bin/
```

Cron file: `/etc/cron.d/npd-fineract-ecosystem` (không phải systemd timer `fineract-volume.timer`).

Tạm dừng volume:

```bash
sudo sed -i 's/^\(\* \* \* \* \* .*run-job.sh volume\)/# PAUSED: \1/' /etc/cron.d/npd-fineract-ecosystem
# hoặc khi cài lại:
cd ~/npd-fineract && PAUSE_VOLUME=1 bash scripts/ecosystem/install.sh
```

Bật lại:

```bash
sudo sed -i 's/^# PAUSED: //' /etc/cron.d/npd-fineract-ecosystem
grep volume /etc/cron.d/npd-fineract-ecosystem
```

Cài / cập nhật scripts:

```bash
cd ~/npd-fineract && git pull
PAUSE_VOLUME=1 bash scripts/ecosystem/install.sh   # cần sudo cho cron/logrotate; không sudo vẫn copy *.py vào bin/
```

---

## 4. Vấn đề đã gặp & cách xử lý

### 4.1 `Transaction date cannot be in the future`

- Bot TZ **Asia/Ho_Chi_Minh (+07)** có thể đã sang ngày mới; pod trước đây **UTC** vẫn ngày hôm trước.
- Volume gửi ngày local bot → Fineract reject → spam 400 → Ingress **503** → web chết.
- Fix script: `ensure_business_date()` trong `scripts/ecosystem/common.py`:
  - Ping API trước; **fail-fast** nếu down (đừng spam).
  - Cố enable `enable-business-date` (GET config → PUT by id).
  - Fallback ngày giao dịch = **UTC today** (không dùng lịch bot).
- Chart có `TZ=Asia/Ho_Chi_Minh` (values) — cần image/values đã sync mới chắc pod khớp bot.

### 4.2 curl health `000`

- Thường = **DNS sai host** (`fineract.apps.ocp.local`) hoặc thiếu `/etc/hosts`.
- Khi pod Ready + endpoints có IP mà host đúng → `200`.
- `svc:200` + host `000` = chỉ Ingress/DNS, app vẫn sống.

### 4.3 Too many open files / EMFILE trên bot

- Trước: mỗi phút 1 file log → `tail -f *.log` vỡ.
- Nay: **1 file / job / ngày** append (`logs/volume-YYYYMMDD.log`), cleanup 7 ngày.

### 4.4 Volume `fail=40` rồi `fail=0`

- Khi API 503 / sai ngày → fail hàng loạt.
- Sau fix UTC + API lên: verified **`summary ok` transfer/deposit/withdraw, `fail=0`**.

### 4.5 Business date “not enabled”

- Config global `enable-business-date` mặc định tắt.
- Script cố bật; nếu không được vẫn chạy txn với ngày UTC (system date pod).
- App log FAIL vẫn có nếu rule domain khác.

---

## 5. Logging — hai lớp (đừng nhầm)

### A) Log **scripts** (bot)

File: `~/npd-fineract-ecosystem/logs/volume-YYYYMMDD.log`

Mẫu (sau commit `1f9b02d500`):

```text
[volume] ok txn.transfer FT=ECO-V1-... id=1234 amount=51.707 VND | client=5 sav=101 Name A → client=8 sav=204 Name B | date=... | corr=... trace=...
```

### B) Log **app** Fineract (pod) — banking-demo style

Code: `BusinessTxnLogger`  
`fineract-core/.../logging/BusinessTxnLogger.java`  
Hooks: transfer/deposit/withdraw + **client create**, **loan apply/approve/disburse/repay**.  
Cần **rebuild image** sau commit có các hook này.

Mẫu kỳ vọng sau deploy:

```text
[transfer] SUCCESS id=1234 P2P 51.707đ | Nguyen Van A 000000001 → Tran Thi B 000000002 | ECO-V1-a1b2c3d4
{"ts":"...","event":"transfer_success",...}
[deposit] SUCCESS ...
[withdraw] SUCCESS ...
[client] SUCCESS create id=4001 | Name … 000000001 | -
[loan] SUCCESS apply loan=8899 1.000.000đ | Name … loan=8899 | -
[loan] SUCCESS approve loan=8899 …
[loan] SUCCESS disburse id=… …
[loan] SUCCESS repay id=… 150.000đ | Name … loan=8899 | -
```

Xem:

```bash
kubectl -n npd-fineract logs -f deploy/fineract-server \
  | grep -E '\[transfer\]|\[deposit\]|\[withdraw\]|\[loan\]|\[client\]|transfer_success|loan_repay'
```

Tech detail (tùy chọn): `FINERACT_LOG_TECH_DETAIL=true` → dòng `[tech] … qs=…`; Hibernate SQL chỉ khi set `LOGGING_LEVEL_ORG_HIBERNATE_SQL=DEBUG` (ồn).

### C) Access log HTTP

`RequestResponseFilter` — `[domain] HTTP METHOD path status= durationMs= flow=` (+ `[tech]` nếu bật)

### D) Logback + Trace ID

- Backend: **Logback** (không Log4j). File: `fineract-provider/src/main/resources/logback-spring.xml`
- Pattern **không hard-code** trong XML; dùng `${CONSOLE_LOG_PATTERN}`.
- Trace ID đã gắn qua env (`deploy/dev-k8s/values/values-observability.yaml`):

```yaml
OTEL_INSTRUMENTATION_LOGBACK_MDC_ENABLED: "true"
CONSOLE_LOG_PATTERN: "%d{yyyy-MM-dd HH:mm:ss.SSS} %5p [%X{correlationId}] [trace=%X{trace_id}%X{traceId}] [%tenantId] --- [%t] %-40.40logger{39} : %m%n"
```

- Correlation: header `X-Correlation-ID` → MDC `correlationId`
- Scripts gửi thêm `traceparent` (W3C) → OTel → `trace_id` trong MDC

---

## 6. Observability / Instana / Grafana

| Thành phần | Ghi chú |
|------------|---------|
| OTel javaagent | → collector `observability` ns → Instana |
| Headers capture | `X-Correlation-ID`, `X-Business-Flow`, `X-Business-Step` |
| Tra trace | Dùng **Trace ID** từ bot log `trace=` hoặc MDC; đừng kỳ vọng search corr trên mọi UI Instana |
| Grafana | Dashboard `npd-fineract` (`dashboards/npd-fineract.json`), ServiceMonitor, PrometheusRules |
| Alerts | `team=fineract` → Telegram (`telegram-fineract` trong cloud-native-platform) |
| Rules path | `phase9-gitops-platform/monitoring/manifests/prometheusrules/fineract.yaml` |
| ServiceMonitor | `monitoring` ns, selector `app=fineract-server`, path `/fineract-provider/actuator/prometheus` |

BPM = chuỗi REST (không EJB/MDB). Flow header: `bpm.client.onboard`, `bpm.loan.origination`, `bpm.loan.repay`.

### Grafana BPM “No data” — checklist

**Root cause (đã xác nhận trên cluster):** stock Micrometer `http_server_requests_*` gắn hầu hết Jersey API thành **`uri="UNKNOWN"`** (chỉ actuator có path thật). Panel BPM filter `accounttransfers` → luôn trống dù volume đang chạy.

**Fix app:** `RequestResponseFilter` ghi metric **`fineract_http_server_requests_seconds_*`** với URI normalize (`/api/v1/accounttransfers`, `/api/v1/savingsaccounts/{id}/transactions`, …) + tag `flow` = `X-Business-Flow`.  
Dashboard BPM dùng metric này (cần **rebuild image** + sync dashboard).

1. Sau deploy image mới:
   ```bash
   kubectl -n npd-fineract exec deploy/fineract-server -- wget -qO- http://127.0.0.1:8080/fineract-provider/actuator/prometheus \
     | grep fineract_http_server_requests_seconds_count | head
   ```
2. Explore:
   ```promql
   topk(20, sum by (uri,flow,status) (rate(fineract_http_server_requests_seconds_count{namespace="npd-fineract"}[5m])))
   ```
3. Stock `http_server_requests` vẫn `UNKNOWN` — chỉ để DEBUG, không dùng cho BPM.

---

## 7. Ecosystem jobs (Instana scenarios)

| Job | Cron | Flow |
|-----|------|------|
| seed | CN 04:00 | products + clients/savings/loans |
| volume | mỗi phút | V1 transfer / V2 deposit / V3 withdraw |
| bpm-onboard | */5 | B1 create→savings→deposit |
| bpm-loan | 2-57/5 | B2 originate + B3 repay |

`.env`: `/home/sysadmin/npd-fineract-ecosystem/.env`  
`FINERACT_URL=https://npd-fineract.co/fineract-provider/api/v1`  
Auth: Basic `mifos`/`password`.

---

## 8. Commits gần đây (dev-k8s) — thứ tự

1. `b7c4c951fa` — **App** business transfer/deposit/withdraw log (pretty + JSON) ← **chưa chắc đã lên cluster**
2. `1f9b02d500` — Script volume log chi tiết FT / from→to
3. `790ca2caf7` — install.sh không root; PAUSE_VOLUME; enable business-date by id
4. `2a1e4c6e2f` — fail-fast khi API down; UTC dates
5. `abfc7004e4` — TZ / business date align
6. `634785d49b` — daily append logs (anti-EMFILE)

---

## 9. Việc **còn lại** (làm tiếp trên máy khác)

### P0 — Deploy log app mới

1. Jenkins job **npd-fineract** / `BUILD_TARGET=fineract-server` build từ `dev-k8s` (commit ≥ `b7c4c951fa`).
2. Harbor tag mới → bump `values-images.yaml` (hoặc CI auto) → Argo sync `fineract-app`.
3. Xác nhận pod image mới; chạy volume; `kubectl logs` thấy `[transfer] SUCCESS`.

### P1 — Observability values trên cluster

- Đảm bảo Argo đã apply `values-observability.yaml` (CONSOLE_LOG_PATTERN + OTel MDC).
- Kiểm tra 1 dòng log pod có `[trace=...]` và `[correlationId]`.

### P2 — Business date (tuỳ chọn)

- Nếu muốn dùng BUSINESS_DATE API: bật config + set date ổn định; hoặc sync TZ pod = VN.

### P3 — Bot cron ổn định

- Volume cron đang chạy lại sau khi unpause.
- Theo dõi `fail=0` vài chu kỳ; nếu API down script mới sẽ fail-fast (không spam 40 txn).

### P4 — Không làm lại

- Đừng dùng host `*.apps.ocp.local` cho Fineract NPD.
- Đừng `tail -f logs/*.log` (glob).
- Đừng cài/chạy ecosystem trên **master**.

---

## 10. Lệnh “check nhanh” 1 phút

**Master:**

```bash
kubectl -n npd-fineract get deploy,po
curl -sk -o /dev/null -w '%{http_code}\n' https://npd-fineract.co/fineract-provider/actuator/health
kubectl -n npd-fineract logs deploy/fineract-server --tail=50 | grep -E '\[transfer\]|HTTP POST|trace='
```

**Bot:**

```bash
grep volume /etc/cron.d/npd-fineract-ecosystem
tail -20 ~/npd-fineract-ecosystem/logs/volume-$(date +%Y%m%d).log
curl -sk -o /dev/null -w '%{http_code}\n' https://npd-fineract.co/fineract-provider/actuator/health
```

---

## 11. File code then chốt (đường dẫn)

| File | Việc |
|------|------|
| `npd-fineract/.../BusinessTxnLogger.java` | Pretty + JSON business log |
| `npd-fineract/.../AccountTransfersWritePlatformServiceImpl.java` | Hook transfer SUCCESS/FAIL |
| `npd-fineract/.../SavingsAccountWritePlatformServiceJpaRepositoryImpl.java` | Hook deposit/withdraw |
| `npd-fineract/.../RequestResponseFilter.java` | HTTP access INFO |
| `npd-fineract/scripts/ecosystem/common.py` | business date, FT, client_label |
| `npd-fineract/scripts/ecosystem/job_volume_txn.py` | volume detailed script logs |
| `npd-fineract/scripts/ecosystem/install.sh` | bin/, cron, PAUSE_VOLUME |
| `npd-fineract/deploy/dev-k8s/values/values-observability.yaml` | OTel + CONSOLE_LOG_PATTERN |
| `cloud-native-platform/.../prometheusrules/fineract.yaml` | Alerts team=fineract |

---

## 12. Prompt gợi ý cho agent trên máy mới

> Tiếp tục NPD Fineract lab theo `cloud-native-platform/docs/NPD-FINERACT-HANDOFF.md`.  
> Ưu tiên: xác nhận Jenkins đã build `b7c4c951fa` (BusinessTxnLogger), Argo sync image, kiểm tra pod log `[transfer] SUCCESS` khi volume chạy trên bot.  
> Host API chỉ `npd-fineract.co`. Ecosystem chỉ trên bot qua `./bin/run-job.sh`.

---

*Cập nhật: 2026-11-30 — session Cursor trên máy Admin/Desktop/OCP.*
