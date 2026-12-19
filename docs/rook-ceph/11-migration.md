# Phase 9 — Migrate dữ liệu ứng dụng từ NFS sang Ceph

> Trạng thái: **bước 0 (giảm dung lượng Elasticsearch) đã chuẩn bị, chờ push**. Các đợt migrate chưa bắt đầu.
> Tiền đề: Phase 7 và 8 đóng, Ceph `HEALTH_OK`, alert dung lượng `CephOSDUsageHigh` (70%) đang chạy.

## 1. WHY

Mọi PVC ứng dụng (21 PVC, `nfs-csi`) nằm trên một VM NFS duy nhất `10.100.1.180`: NFS hỏng là mọi ứng dụng có trạng thái dừng. Ceph đã qua kiểm thử chịu lỗi (Phase 7: mất 1 OSD, 1 MON, 1 storage node vẫn phục vụ). Chuyển dữ liệu sang `ceph-rbd` bỏ được điểm hỏng đơn này cho phần dữ liệu chuyển được.

Ràng buộc giữ nguyên trong suốt Phase 9: không xoá PV/PVC NFS (giữ làm đường quay lui), không đổi default StorageClass, không tự động migrate, mỗi ứng dụng cutover phải được duyệt riêng, replication của Ceph không phải backup.

## 2. Kiểm kê và dung lượng (2026-12-19, `du` trên NFS server)

| Nhóm | PVC | Dữ liệu thật | PVC hiện khai báo |
|------|-----|-------------:|------------------:|
| Lớn | Elasticsearch `elasticsearch-data-es-es-default-0` | 131 GB | 50Gi |
| | MinIO `minio` | 53 GB | 200Gi |
| | `harbor-registry` | 21 GB | 30Gi |
| Vừa | Prometheus | 7.1 GB | 20Gi |
| | PostgreSQL primary + read | 2 × 3.8 GB | 1Gi |
| | Ollama | 1.8 GB | 20Gi |
| | Jenkins | 0.7 GB | 8Gi |
| Nhỏ | Kafka ×3, Redis ×3, Harbor DB/Redis/jobservice, Grafana, Alertmanager, Vault, RabbitMQ | < 0.3 GB | |

- Ngưỡng vận hành Ceph (70% raw) **~105 GB dữ liệu**; Ceph chặn ghi ở 95%.
- NFS không áp quota: ES và PostgreSQL đang **vượt** dung lượng PVC khai báo. RBD có kích thước cứng → PVC Ceph phải tạo theo dữ liệu thật + dư, không theo kích thước cũ.
- Thư mục không thuộc PVC nào (`observability_old_20261003` ~29 GB, `logging/npd-logs-master-0` 7.9 GB): không migrate, không xoá trong Phase 9.

## 3. Phạm vi và thứ tự (người dùng duyệt 2026-12-19)

1. **Bước 0**: giảm dung lượng Elasticsearch (mục 4), tính lại capacity sau khi ES ổn định.
2. Các đợt migrate, rủi ro thấp trước:
   1. Grafana, Alertmanager, Jenkins, Ollama
   2. Harbor (registry, DB, Redis, jobservice)
   3. Prometheus
   4. Redis, RabbitMQ, Kafka
   5. PostgreSQL, Vault
   6. Elasticsearch (khi bước 0 đã đưa ES về ~10–12 GB)
3. **MinIO ở lại NFS** cho tới khi mở rộng Ceph: kể cả sau bước 0, tổng ~104 GB chạm ngưỡng 70%.

| Kịch bản | Dữ liệu trên Ceph |
|----------|------------------:|
| Đợt 1–5 | ~39 GB |
| Đợt 1–6 (ES sau bước 0) | ~51 GB |
| Thêm MinIO | ~104 GB (không làm) |

Mọi Application quản lý các workload trên đều auto-sync + selfHeal, và app-of-apps cha cũng selfHeal → không scale/patch tay được. Cách dừng ứng dụng và trỏ sang PVC mới cho từng chart sẽ viết ở mục 5 trước đợt 1.

## 4. Bước 0 — giảm dung lượng Elasticsearch

### 4.1 WHY

`traces-apm-default` chiếm **122/130 GB** của ES. OTel Collector gửi 100% trace sang APM Server (~29 triệu span/ngày, ~10 GB/ngày). Chính sách mặc định `traces-apm.traces-default_policy` rollover ở 50 GB/30 ngày và xoá 10 ngày sau rollover → ES luôn giữ ~100–150 GB trace. Log `logs-*` (giữ 7 ngày) chỉ ~4.3 GB.

### 4.2 WHAT

| Thay đổi | File | Hiệu lực |
|----------|------|----------|
| ILM `traces-apm-retention-2d`: rollover 1 ngày hoặc 10 GB/shard, xoá 2 ngày sau rollover | `manifests/elastic/es-setup.yaml` | Index trace tạo sau thay đổi |
| Gắn policy vào component template `traces-apm@custom` (giữ `replicas: 0`) | như trên | như trên |
| Rollover `traces-apm-default` một lần nếu write index chưa dùng policy mới | như trên | Ngay khi Job `es-setup` chạy |
| Tách pipeline trace: `traces` (100% → Instana + spanmetrics), `traces/apm` (`probabilistic_sampler` 10% → APM Server) | `values/values-otel-collector.yaml` | Khi pod collector mới chạy |

`es-setup` chạy mỗi lần sync và **hằng ngày 03:00 ghi đè mọi `@custom` của APM** → không sửa retention trực tiếp trên ES, chỉ sửa qua Git.

Không làm: không xoá index nào. Ba index cũ giữ policy cũ và tự bị xoá: `…2026.12.07-000005` (~12-22), `…2026.12.12-000007` (~12-27), `…2026.12.17-000009` (~10 ngày sau lần rollover ở bước này).

Ảnh hưởng chấp nhận: Kibana APM chỉ còn 10% trace, throughput/latency trong Kibana tính trên mẫu. Số liệu đầy đủ xem ở Grafana (spanmetrics) và Instana.

### 4.3 HOW

Hai Application `observability-elastic-stack` và `observability-otel-collector` đều auto-sync → **push lên `main` là triển khai**.

```bash
# Trước khi push: ghi mốc
kubectl -n observability get pod -l app.kubernetes.io/name=opentelemetry-collector -o wide
# (dùng lại hàm es() + port-forward ở mục 4.4)
es '_cat/indices/.ds-traces-apm-default-*?v&h=index,docs.count,store.size,creation.date.string'

# Sau khi push (Argo poll ~3 phút)
kubectl -n argocd get applications.argoproj.io observability-elastic-stack observability-otel-collector
kubectl -n observability get job es-setup
kubectl -n observability logs job/es-setup --tail=20
kubectl -n observability rollout status deploy/opentelemetry-collector --timeout=180s
kubectl -n observability logs deploy/opentelemetry-collector --since=10m | grep -iE 'error|invalid' | head
```

### 4.4 Validation

```bash
PW=$(kubectl -n observability get secret es-es-elastic-user -o jsonpath='{.data.elastic}' | base64 -d)
kubectl -n observability port-forward svc/es-es-http 9200:9200 >/dev/null 2>&1 & PF=$!; sleep 3
es() { curl -sk -K <(printf 'user = "elastic:%s"\n' "$PW") "https://localhost:9200/$1"; }

es '_ilm/policy/traces-apm-retention-2d?filter_path=*.policy.phases'; echo
es '_component_template/traces-apm@custom?filter_path=component_templates.component_template.template.settings'; echo
es '_data_stream/traces-apm-default' | jq -r '.data_streams[0].indices[] | "\(.index_name)\t\(.ilm_policy)"'
# Sau ~1 giờ: số doc của write index mới / giờ phải ≈ 10% trước đây (~1.2 triệu/giờ → ~120 nghìn/giờ)
es '_cat/indices/.ds-traces-apm-default-*?v&h=index,docs.count,store.size,creation.date.string'

kill $PF; unset PW
```

### 4.5 Acceptance criteria

1. Job `es-setup` Completed, log có `ILM traces-apm-retention-2d OK`, `traces policy: True` và một dòng `rollover`.
2. Write index mới của `traces-apm-default` có `ilm_policy = traces-apm-retention-2d`; các index cũ giữ policy cũ.
3. Collector rollout xong, không có lỗi config/export; tốc độ ghi trace vào ES giảm ~10 lần.
4. Grafana: dashboard dùng spanmetrics (request rate, latency) không đổi so với trước khi push.
5. ES vẫn `green`.
6. Sau khi 3 index cũ hết hạn (~cuối tháng 12): ES ≤ ~15 GB → tính lại capacity, xác nhận đợt 6.

### 4.6 Rollback

- `git revert` commit → Argo sync lại: collector gửi 100% trace sang APM; `es-setup` đặt lại `traces-apm@custom` chỉ còn `replicas: 0`, index trace tạo sau lần rollover kế tiếp quay về policy mặc định.
- Index đã gắn `traces-apm-retention-2d` vẫn bị xoá sau 2 ngày. Muốn giữ: `PUT <index>/_settings {"index.lifecycle.name":"traces-apm.traces-default_policy"}` trước khi hết hạn.
- Collector lỗi config: Deployment 1 replica, rolling update giữ pod cũ tới khi pod mới Ready → trace không mất; revert là đủ.

### 4.7 Rủi ro

| Rủi ro | Giảm thiểu |
|--------|-----------|
| Template APM không tham chiếu `traces-apm@custom` → policy không áp | Log `traces policy: False` → script không rollover; sửa tên component template rồi chạy lại |
| Sampling làm mất trace lỗi hiếm trong Kibana | Instana vẫn nhận 100%; cân nhắc tail sampling (giữ mọi trace lỗi) sau |
| `k8sattributes` chạy 2 lần (2 pipeline) | CPU collector tăng nhẹ; theo dõi limit 500m |

## 5. Quy trình migrate cho từng ứng dụng

Viết trước đợt 1: cách dừng ứng dụng khi Argo selfHeal, tạo PVC `ceph-rbd` tên mới (PVC NFS giữ nguyên), copy + checksum, trỏ chart sang PVC mới (`existingClaim` hoặc đổi template StatefulSet), kiểm tra, rollback về PVC NFS.
