# Phase 9 — Migrate dữ liệu ứng dụng từ NFS sang Ceph

> Trạng thái: **bước 0 (giảm dung lượng Elasticsearch) đã triển khai 2026-12-20**, tiêu chí 1–3, 5 đạt; tiêu chí 6 chờ index cũ hết hạn (~12-30). Đợt 1 (Ollama, Grafana, Alertmanager, Jenkins) **đã chạy trên Ceph (mục 5)**. Đợt 2 (Harbor) **đã chạy trên Ceph 2026-12-20 (mục 6)**. Đợt 3 (Prometheus) **đã chạy trên Ceph 2026-12-20 (mục 7)**. Đợt 4 (RabbitMQ, Vault) **đã chạy trên Ceph 2026-12-20 (mục 8)**. Đợt 5 (PostgreSQL) **đã chạy trên Ceph 2026-12-20 (mục 10)**. Đợt 6 (Redis) **đã chạy trên Ceph 2026-12-20 (mục 11)**. Đợt 7 (Kafka) **đã chạy trên Ceph 2026-12-20 (mục 12, có sự cố 12.4)**; đợt 8 (ES) xem mục 9.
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
   7. MinIO (cuối cùng, điều kiện ở dưới)
3. **Mục tiêu cuối: không còn dùng NFS** (người dùng xác nhận 2026-12-19). Không có đĩa OSD mới, nên MinIO chỉ chuyển khi đủ một trong các điều kiện:
   - dữ liệu MinIO giảm để tổng ≤ ~95 GB (toàn bộ 53 GB nằm ở bucket `movies`, các bucket khác rỗng), hoặc
   - nới các VMDK OSD hiện có (cả 3 node cùng mức, vì `size 3` trên 3 host bị giới hạn bởi OSD nhỏ nhất) khi datastore còn ≥ 20% trống sau khi nới.
   - Thực tế 2026-12-20: datastore4 chỉ còn 21.8% trống → nới được ~+17 GB/OSD, không đáng kể. Đề xuất (chưa duyệt): chuyển MinIO khi Ceph ~69% (dưới `nearfull` 85%), không upload phim mới trong giai đoạn này; sau khi tắt NFS (VM `npd-storage` trên datastore2, 402 GB) mới tính dời VM khác sang datastore2 để giải phóng datastore1/4 rồi nới OSD. Ví dụ: Storage vMotion `npd-worker05` (ds1 → ds2, 136 GB) và `npd-worker01` (ds4 → ds2, 128 GB) → mỗi OSD nới được ~+130 GB (150 → ~280 GB) mà mọi datastore vẫn ≥ 20% trống; Ceph dùng được ~280 GB.
4. Sau khi mọi PVC đã chuyển: quyết định riêng (cần duyệt) về đổi default StorageClass sang `ceph-rbd`, xử lý thư mục mồ côi trên NFS, nơi đặt backup ngoài Ceph (bucket MinIO `backups` không được coi là backup khi nằm trên Ceph), rồi mới tắt NFS.

| Kịch bản | Dữ liệu trên Ceph | % của 150 GB |
|----------|------------------:|-------------:|
| Đợt 1–5 | ~39 GB | 26% |
| Đợt 1–6 (ES sau bước 0) | ~51 GB | 34% |
| Đợt 1–7 (MinIO 53 GB, chưa dọn) | ~104 GB | 69% — sát `CephOSDUsageHigh`, không còn chỗ tăng |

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

### 5.1 Nguyên tắc

| Vấn đề | Cách xử lý |
|--------|-----------|
| Không được xoá PVC NFS, mà tên PVC cũ đã bị chiếm | PVC Ceph mang **tên mới** (`<tên cũ>-ceph`); chart trỏ sang bằng `existingClaim`. StatefulSet do operator quản lý (Alertmanager, Prometheus) thì đổi tên `volumeClaimTemplate` |
| Argo selfHeal trả replicas về 1 ngay khi scale tay; app-of-apps cha cũng selfHeal nên không sửa tay `syncPolicy` của Application con được | **Commit A** bỏ `automated` của Application trong Git → mới scale tay được |
| Muốn xem diff trước khi áp | **Commit B** đổi values khi app vẫn tạm dừng → xem diff trong Argo UI → bấm Sync tay |
| PVC Ceph không được mất theo Application | PVC Ceph tạo bằng tay từ `manifests/rook-ceph/migration/` (Argo không quản lý → xoá/prune app không chạm tới) |
| PVC NFS do chart tạo trở thành "thừa" khi dùng `existingClaim` → app `OutOfSync` (cần prune) | Gắn annotation `IgnoreExtraneous` + `Prune=false` lên PVC NFS cũ trước khi sync. App đều có `prune: false` |
| Dữ liệu phải nhất quán | Copy khi workload **đã dừng**; script `rook-ceph-copy-pvc.sh` từ chối chạy nếu còn pod mount PVC, mount nguồn read-only, kiểm md5 từng file |
| Quay lui | PVC NFS giữ nguyên dữ liệu tại thời điểm cutover; revert commit B là chạy lại trên NFS |

### 5.2 Quy trình một ứng dụng

Mỗi ứng dụng là **một lần duyệt riêng**. Ngoài giờ dùng, không chạy song song hai ứng dụng.

| Bước | Ai | Việc | Kiểm tra |
|------|----|------|----------|
| 0 | vận hành | Ghi mốc: pod, PVC, dữ liệu đặc trưng (mục 5.4) | Lưu output |
| 1 | Git | **Commit A**: xoá khối `automated:` trong file Application | `kubectl -n argocd get application <app> -o jsonpath='{.spec.syncPolicy.automated}'` rỗng |
| 2 | kubectl | Dừng workload (lệnh ở mục 5.4) | Không còn pod mount PVC |
| 3 | kubectl | `bash scripts/rook-ceph-copy-pvc.sh <ns> <pvc-nfs> <pvc-ceph>` (xem Job) → thêm `--apply` | Log có `VERIFY_OK`, số entry nguồn = đích |
| 4 | kubectl | Annotation PVC NFS cũ (chỉ app dùng `existingClaim`) | `kubectl get pvc -o yaml` thấy 2 annotation |
| 5 | Git | **Commit B**: đổi values sang PVC Ceph | Argo UI: app `OutOfSync`, diff chỉ gồm volume/PVC + replicas |
| 6 | Argo UI | **Sync** app (tay) → workload chạy lại trên PVC Ceph | Pod `Running`, `claimName` là PVC Ceph |
| 7 | vận hành | Kiểm tra chức năng (mục 5.4) | So với mốc bước 0 |
| 8 | Git | **Commit C**: khôi phục khối `automated:` | App `Synced/Healthy` |
| 9 | kubectl | Xoá Job copy sau khi đã lưu log | — |

Lệnh dùng chung:

```bash
cd ~/cloud-native-platform/phase9-gitops-platform/environments/dev-k8s
# Pod nào đang mount PVC nào
podpvc() { kubectl -n "$1" get pod -o json | jq -r '.items[] | . as $p | .spec.volumes[]? | select(.persistentVolumeClaim) | "\($p.metadata.name)\t\($p.status.phase)\t\(.persistentVolumeClaim.claimName)"'; }
# Annotation cho PVC NFS cũ (bước 4)
keep_old_pvc() { kubectl -n "$1" annotate pvc "$2" argocd.argoproj.io/compare-options=IgnoreExtraneous argocd.argoproj.io/sync-options=Prune=false --overwrite; }
# Capacity Ceph
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph df
```

### 5.3 Chuẩn bị đợt 1 (một lần)

1. Push thay đổi chart Ollama (repo `AI-Cyber-Defense-Platform`: thêm `persistence.existingClaim`, mặc định rỗng → render không đổi, Argo không thấy diff).
2. Kiểm tra: `ceph health` = `HEALTH_OK`, `ceph df` → `ceph-rbd-pool` gần 0 (đợt 1 chỉ ~2.5 GB dữ liệu).
3. Tạo 4 PVC Ceph (cần duyệt): `kubectl apply -f manifests/rook-ceph/migration/wave1-pvcs.yaml` → cả 4 `Bound` (`ceph-rbd` là `Immediate`).

### 5.4 Đợt 1 — chi tiết từng ứng dụng

Thứ tự: Ollama → Grafana + Alertmanager (cùng Application) → Jenkins.

**Ollama** (`ai-security-lab`, 1.8 GB, model tải lại được nếu cần)

| | |
|--|--|
| Application | `AI-Cyber-Defense-Platform/deploy/dev-k8s/argocd/applications/ollama.yaml` (`ai-lab-ollama`) |
| Mốc / kiểm tra | `kubectl -n ai-security-lab exec deploy/ollama -- ollama list` (có `qwen2.5:3b`) |
| Dừng | `kubectl -n ai-security-lab scale deploy/ollama --replicas=0` |
| Copy | `rook-ceph-copy-pvc.sh ai-security-lab ollama-models ollama-models-ceph` |
| Bước 4 | `keep_old_pvc ai-security-lab ollama-models` |
| Commit B | `deploy/dev-k8s/values/values-ollama.yaml`: thêm `persistence.existingClaim: ollama-models-ceph` |
| Ghi chú | Pod chạy trên `npd-worker05` (taint `workload=ai`): nodeplugin RBD đã tolerate taint này (Phase 5). Hook `ollama-pull-model` chạy lại sau sync, model đã có nên xong nhanh |

**Grafana + Alertmanager** (`monitoring`, Application `observability-kube-prometheus-stack`)

| | Grafana | Alertmanager |
|--|---------|--------------|
| Mốc / kiểm tra | `kubectl -n monitoring exec deploy/kube-prometheus-stack-grafana -c grafana -- ls -la /var/lib/grafana` (kích thước `grafana.db`); đăng nhập `npd-grafana.co` | `kubectl -n monitoring exec alertmanager-kube-prometheus-stack-alertmanager-0 -c alertmanager -- amtool --alertmanager.url=http://localhost:9093 silence query` |
| Dừng | `kubectl -n monitoring scale deploy/kube-prometheus-stack-grafana --replicas=0` | `kubectl -n monitoring patch alertmanager kube-prometheus-stack-alertmanager --type merge -p '{"spec":{"replicas":0}}'` |
| Copy | `… monitoring kube-prometheus-stack-grafana kube-prometheus-stack-grafana-ceph` | `… monitoring alertmanager-kube-prometheus-stack-alertmanager-db-alertmanager-kube-prometheus-stack-alertmanager-0 alertmanager-ceph-db-alertmanager-kube-prometheus-stack-alertmanager-0` |
| Bước 4 | `keep_old_pvc monitoring kube-prometheus-stack-grafana` | Không cần (PVC do StatefulSet tạo, không nằm trong Git) |
| Commit B (`values-kube-prometheus-stack.yaml`) | `grafana.persistence.existingClaim: kube-prometheus-stack-grafana-ceph` | `alertmanager.alertmanagerSpec.storage.volumeClaimTemplate`: thêm `metadata.name: alertmanager-ceph-db`, `storageClassName: ceph-rbd` |
| Sau sync, kiểm thêm | Pod mount `kube-prometheus-stack-grafana-ceph` | Operator xoá + tạo lại StatefulSet (template PVC bất biến): `kubectl -n monitoring get sts alertmanager-kube-prometheus-stack-alertmanager -o jsonpath='{.spec.volumeClaimTemplates[0].metadata.name}'` = `alertmanager-ceph-db`; pod mount PVC Ceph |

Trong lúc Alertmanager dừng (vài phút), Prometheus giữ alert và gửi lại khi Alertmanager chạy lại; thông báo đến trễ, không mất.

**Jenkins** (`platform`, 673 MB)

| | |
|--|--|
| Application | `argocd/applications/platform/jenkins.yaml` (`platform-jenkins`, values nằm ngay trong file) |
| Mốc / kiểm tra | `kubectl -n platform exec jenkins-0 -c jenkins -- sh -c 'ls /var/jenkins_home/jobs \| wc -l'`; đăng nhập SSO; chạy 1 pipeline |
| Trước khi dừng | Không có build đang chạy (Manage Jenkins → Prepare for Shutdown) |
| Dừng | `kubectl -n platform scale sts/jenkins --replicas=0` |
| Copy | `… platform jenkins jenkins-ceph` |
| Bước 4 | `keep_old_pvc platform jenkins` |
| Commit B | `persistence.existingClaim: jenkins-ceph` trong `helm.values` |

### 5.5 Acceptance criteria (mỗi ứng dụng)

1. Job copy: `VERIFY_OK`, số entry nguồn = đích, owner/mode thư mục gốc giống nhau.
2. Pod chạy với `claimName` = PVC Ceph; PVC NFS cũ vẫn `Bound`, không pod nào dùng.
3. Kiểm tra chức năng ở mục 5.4 khớp mốc bước 0.
4. Application `Synced/Healthy` sau commit C (PVC cũ không làm app `OutOfSync`).
5. Ceph `HEALTH_OK`, không alert Ceph mới; `ceph df` tăng đúng cỡ dữ liệu đã chép.

### 5.6 Rollback (mỗi ứng dụng)

- Trước bước 6: chỉ cần khôi phục `automated` (commit C) — Argo trả replicas về 1 trên PVC NFS cũ. PVC Ceph để đó hoặc dọn sau.
- Sau bước 6: revert commit B → sync → workload quay về PVC NFS (dữ liệu tại thời điểm cutover). Thay đổi ghi trên Ceph sau cutover sẽ mất, trừ khi chép ngược lại bằng cùng script (đảo nguồn/đích, workload dừng) — script chỉ cho phép đích là `ceph-rbd*`, chép ngược phải sửa tay.
- Alertmanager: revert commit B → operator tạo lại StatefulSet với template cũ → gắn lại PVC NFS cũ.

### 5.7 Rủi ro đợt 1

| Rủi ro | Giảm thiểu |
|--------|-----------|
| Operator không gắn đúng volume khi đổi tên `volumeClaimTemplate` | Kiểm diff trong Argo UI trước khi sync; kiểm `volumeMounts` sau sync; revert commit B |
| Namespace áp Pod Security `restricted` chặn pod copy chạy root | Script kiểm label `enforce` trước khi tạo Job |
| Quên commit C → app không tự sync nữa | Bước 8 là điều kiện đóng ứng dụng; `kubectl -n argocd get applications.argoproj.io -o json \| jq …` (lệnh ở mục kiểm kê) liệt kê app `auto=false` |
| Commit B bị push khi chưa copy | Thứ tự bước trong 5.2; commit B chỉ làm sau khi Job có `VERIFY_OK` |
| Bấm Sync khi Argo chưa thấy commit B (app vẫn ở revision cũ) → workload chạy lại trên PVC NFS và ghi tiếp → bản copy Ceph lỗi thời (gặp ở Jenkins 2026-12-20) | Trước khi Sync: so revision trong Argo UI (hoặc `.status.sync.revision`) với `git rev-parse origin/main`; nếu đã lỡ: dừng lại, copy lại với `--clean-target` (script báo `VERIFY_FAILED` khi đích có entry thừa) |
| Deployment đổi `RollingUpdate` → `Recreate`: Argo (client-side apply) giữ `spec.strategy.rollingUpdate` do API server điền sẵn → `SyncFailed … rollingUpdate: Forbidden` (gặp ở Grafana 2026-12-20) | Trước khi sync commit B: `kubectl -n <ns> patch deploy <name> --type=json -p '[{"op":"replace","path":"/spec/strategy","value":{"type":"Recreate"}}]'` (khớp Git, không đổi pod) |

### 5.8 Kết quả đợt 1 (2026-12-20)

Ollama, Grafana, Alertmanager, Jenkins đã chạy trên Ceph; PVC NFS cũ còn nguyên (`Bound`, không pod nào dùng). Bài học đã đưa vào 5.7: đổi strategy Deployment, kiểm revision Argo trước khi Sync, `--clean-target` khi phải copy lại.

## 6. Đợt 2 — Harbor

### 6.1 WHY và rủi ro riêng

Harbor là nguồn image của ~25 Deployment ở 6 namespace (`npd-banking`, `npd-shop`, `npd-movie`, `npd-fineract`, `ai-security-lab`, …) và đích push của pipeline Jenkins. Trong lúc Harbor dừng (copy registry 21 GB ≈ 15 phút), pod nào khởi động lại trên node chưa có sẵn image sẽ `ImagePullBackOff` (tự hết sau khi Harbor chạy lại). Giảm thiểu: làm lúc ít tác động, không chạy pipeline/deploy trong cửa sổ, kiểm sự kiện pull sau khi xong. Không mất dữ liệu.

### 6.2 WHAT

| PVC NFS (nguồn) | PVC Ceph (đích) | Loại workload | Cách trỏ sang PVC mới |
|-----------------|-----------------|---------------|------------------------|
| `harbor-registry` (21 GB / 30Gi) | `harbor-registry-ceph` 40Gi | Deployment | `persistence.persistentVolumeClaim.registry.existingClaim` |
| `harbor-jobservice` (1Gi) | `harbor-jobservice-ceph` 1Gi | Deployment | `…jobservice.jobLog.existingClaim` |
| `database-data-harbor-database-0` (2Gi) | `harbor-database-ceph` 2Gi | StatefulSet | `…database.existingClaim` |
| `data-harbor-redis-0` (1Gi) | `harbor-redis-ceph` 1Gi | StatefulSet | `…redis.existingClaim` |

Đã đọc chart `harbor` 1.15.0 (`helm pull`): cả 4 `existingClaim` được hỗ trợ; `updateStrategy.type: Recreate` được áp cho registry và jobservice và chart đặt `rollingUpdate: null` (không dính lỗi `Forbidden` như Grafana).

**Điểm khác đợt 1:** với `existingClaim`, chart bỏ `volumeClaimTemplates` của hai StatefulSet `harbor-database` và `harbor-redis`. `volumeClaimTemplates` bất biến → Sync sẽ `SyncFailed`. Cách xử lý (đã dừng workload, không đụng PVC): xoá riêng hai StatefulSet trước khi Sync (PVC tạo từ template được giữ lại, `persistentVolumeClaimRetentionPolicy` mặc định `Retain`); Argo tạo lại StatefulSet từ Git.

### 6.3 HOW

| Bước | Việc |
|------|------|
| 0 | Mốc: Harbor đăng nhập được, số project/repository, `docker pull` thử 1 image; `ceph df`, `ceph health` |
| 1 | Tạo 4 PVC: `kubectl apply -f manifests/rook-ceph/migration/wave2-harbor-pvcs.yaml` (dry-run trước) |
| 2 | Commit A: comment `automated` trong `argocd/applications/platform/harbor.yaml`; xác nhận `automated=` rỗng |
| 3 | Dừng: scale 0 mọi Deployment (`core`, `jobservice`, `registry`, `nginx`, `portal`) và StatefulSet (`harbor-database`, `harbor-redis`) |
| 4 | Copy 4 PVC bằng `rook-ceph-copy-pvc.sh` (nhỏ trước, registry cuối, `--timeout 3600`) |
| 5 | Annotation `IgnoreExtraneous` + `Prune=false` cho `harbor-registry` và `harbor-jobservice` (hai PVC do chart render); hai PVC của StatefulSet không nằm trong Git |
| 6 | Commit B: bốn `existingClaim` + `updateStrategy.type: Recreate`; kiểm revision Argo = `origin/main`; xem App Diff |
| 7 | Xoá StatefulSet `harbor-database`, `harbor-redis` (PVC giữ nguyên); Sync thủ công |
| 8 | Kiểm tra, commit C (bật lại `automated`), xoá 4 Job copy |

### 6.4 Acceptance criteria

1. Bốn Job `VERIFY_OK`, số entry nguồn = đích.
2. Mọi pod Harbor `Running`, dùng 4 PVC `*-ceph` (`/dev/rbd*`); PVC NFS cũ `Bound`, không pod nào dùng.
3. Đăng nhập `npd-harbor.co`, số project/repository khớp mốc; `docker pull` image thử OK; một pipeline Jenkins push được image.
4. Không pod ứng dụng nào kẹt `ImagePullBackOff` sau khi xong.
5. Application `Synced/Healthy` sau commit C; Ceph `HEALTH_OK`.

### 6.5 Rollback

Trước bước 7: khôi phục `automated` (Harbor trở về PVC NFS cũ). Sau bước 7: revert commit B, Sync (StatefulSet lại bị `volumeClaimTemplates` đổi → xoá StatefulSet như bước 7 rồi Sync); Harbor quay về PVC NFS với dữ liệu tại thời điểm cutover.

### 6.6 Kết quả (2026-12-20)

4 Job `VERIFY_OK` (registry 20.3 GiB trong 260 s); Harbor dừng ~40 phút; mọi thành phần `healthy`; không pod nào `ImagePullBackOff`. Trước đợt này phải xử lý `MON_CLOCK_SKEW` do ESXi không có NTP (decision log 2026-12-20).

## 7. Đợt 3 — Prometheus

### 7.1 WHY và ảnh hưởng

Prometheus (7.1 GB, `retention: 7d`, `retentionSize: 18GB`) là nguồn metrics và nơi đánh giá alert của cả cluster. Trong lúc dừng (~5–10 phút): mất điểm metrics của khoảng đó, alert không được đánh giá (sự cố xảy ra đúng lúc đó báo trễ). Dữ liệu 7 ngày trước giữ nguyên.

### 7.2 WHAT

| | NFS (nguồn) | Ceph (đích) |
|--|-------------|-------------|
| PVC | `prometheus-kube-prometheus-stack-prometheus-db-prometheus-kube-prometheus-stack-prometheus-0` (20Gi) | `prometheus-ceph-db-prometheus-kube-prometheus-stack-prometheus-0` (20Gi, `wave3-prometheus-pvcs.yaml`) |
| Template | tên mặc định, `storageClassName: nfs-csi` | `metadata.name: prometheus-ceph-db`, `storageClassName: ceph-rbd` |

Cùng cách với Alertmanager (mục 5.4): đổi tên `volumeClaimTemplate` → operator tạo lại StatefulSet và gắn PVC đã chép sẵn. Operator mount PVC với `subPath: prometheus-db`; script chép cả gốc PVC nên giữ nguyên cấu trúc.

### 7.3 HOW

| Bước | Việc |
|------|------|
| 0 | Mốc: pod Prometheus, `du` TSDB, số target `up`, truy vấn mẫu xa nhất (`prometheus_tsdb_lowest_timestamp_seconds`) |
| 1 | Apply PVC (dry-run trước) |
| 2 | Commit A: comment `automated` trong `argocd/applications/observability/kube-prometheus-stack.yaml` (cả Grafana, Alertmanager trong app này tạm không tự sync) |
| 3 | Dừng: `kubectl -n monitoring patch prometheus kube-prometheus-stack-prometheus --type merge -p '{"spec":{"replicas":0}}'` |
| 4 | Copy bằng `rook-ceph-copy-pvc.sh` |
| 5 | Commit B: `prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.metadata.name: prometheus-ceph-db`, `storageClassName: ceph-rbd`; kiểm values đã vào Application; App Diff chỉ có Prometheus CR (storage + replicas) |
| 6 | Sync thủ công; kiểm StatefulSet `volumeClaimTemplates[0]` = `prometheus-ceph-db`, pod mount PVC Ceph, `prometheus_tsdb_lowest_timestamp_seconds` khớp mốc, target `up` |
| 7 | Commit C (bật lại `automated`), xoá Job copy |

PVC NFS cũ do StatefulSet tạo (không nằm trong Git) → không cần annotation.

### 7.4 Rollback

Trước bước 6: bỏ `replicas: 0` (`kubectl patch … '{"spec":{"replicas":1}}'`) + commit C → Prometheus chạy lại trên PVC NFS. Sau bước 6: revert commit B, Sync → operator tạo lại StatefulSet với template cũ, gắn PVC NFS (thiếu metrics từ lúc cutover).

## 8. Đợt 4 — RabbitMQ, Vault

### 8.1 WHY và ảnh hưởng

Hai ứng dụng một replica, dữ liệu nhỏ → copy nguyên khối như đợt 1. RabbitMQ dừng: producer/consumer (banking, npd-shop…) mất kết nối AMQP vài phút, message đã persist giữ nguyên. Vault dừng: Agent Injector không render được secret cho **pod mới** (pod đang chạy không ảnh hưởng); sau khi chạy lại Vault ở trạng thái **sealed** → người dùng unseal (Shamir 1 share / threshold 1, key không ghi vào chat/Git/log).

Mốc 2026-12-20: RabbitMQ 4 queue (`account/transfer/auth/notification.requests`), đều 0 message, 1 user `banking`; Vault 1.17.2, Initialized, Sealed=false, storage `file`.

### 8.2 WHAT

| | NFS (nguồn) | Ceph (đích, `wave4-rabbitmq-vault-pvcs.yaml`) | Cách trỏ |
|--|-------------|-------------|----------|
| RabbitMQ | `rabbit/rabbitmq-data` (khai báo trong `manifests/rabbitmq/rabbitmq.yaml`) | `rabbitmq-data-ceph` 8Gi | Đổi `claimName`, bỏ PVC NFS khỏi Git (annotation `IgnoreExtraneous` + `Prune=false` trước) |
| Vault | `vault/data-vault-0` (volumeClaimTemplate của chart) | `vault-data-ceph` 2Gi | Chart không có `existingClaim` → `dataStorage.enabled: false` + `server.volumes`/`server.volumeMounts` mount `vault-data-ceph` vào `/vault/data`. StatefulSet mất `volumeClaimTemplates` (immutable) → xoá StatefulSet trước Sync (như Harbor) |

### 8.3 HOW

| Bước | Việc |
|------|------|
| 0 | Mốc: RabbitMQ `rabbitmqctl list_queues name messages` + `list_users`; Vault `vault status` (Initialized, Sealed=false), `du` |
| 1 | Commit A: comment `automated` trong `infra/rabbitmq.yaml`, `platform/vault.yaml`; refresh app cha, kiểm `automated=` rỗng |
| 2 | Apply PVC (dry-run trước) |
| 3 | RabbitMQ: `kubectl -n rabbit scale sts rabbitmq --replicas=0` → copy → annotate `rabbitmq-data` → commit B → kiểm App Diff → Sync → validation |
| 4 | Vault: `kubectl -n vault delete sts vault` (PVC giữ) → copy `data-vault-0` → `vault-data-ceph` → commit B → kiểm App Diff → Sync → unseal → validation |
| 5 | Commit C (bật lại `automated` cả hai), xoá Job copy |

### 8.4 Acceptance criteria

- RabbitMQ: pod mount `rabbitmq-data-ceph`, cùng danh sách queue/user và số message như mốc, app kết nối lại.
- Vault: pod mount `vault-data-ceph`, `vault status` Sealed=false, đọc được `secret/rabbitmq/admin` (chỉ kiểm metadata, không in giá trị), pod mới có annotation inject khởi động được.

### 8.5 Rollback

RabbitMQ: revert commit B, Sync → StatefulSet gắn lại `rabbitmq-data` (message mới sau cutover mất). Vault: revert commit B, xoá StatefulSet, Sync → StatefulSet tạo lại với template cũ, gắn lại `data-vault-0` (PVC còn nguyên) → unseal.

### 8.6 Kết quả (2026-12-20)

Copy `VERIFY_OK` (RabbitMQ 61 entries/248K, Vault 339 entries/1.3M). RabbitMQ khởi động lại trong ~15 s trên `/dev/rbd2`, 4 queue + user `banking` khớp mốc, client banking kết nối lại ngay. Vault trên `/dev/rbd0`, unseal xong, Sealed=false. Downtime tổng ~10 phút.

`platform-vault` còn OutOfSync ở `MutatingWebhookConfiguration/vault-agent-injector-cfg`: chart render `caBundle: ""`, injector tự điền lúc chạy — lệch có từ trước, không do migration. Commit C thêm `ignoreDifferences` (`.webhooks[].clientConfig.caBundle`) + `RespectIgnoreDifferences=true` để selfHeal không xoá `caBundle`.

## 9. Kế hoạch các đợt còn lại (người dùng duyệt 2026-12-20)

| Đợt | Ứng dụng | Cách | Ghi chú |
|-----|----------|------|---------|
| 5 | PostgreSQL (`postgres-ha`, banking/kong…) | Primary: copy → `primary.persistence.existingClaim`; read replica: PVC Ceph rỗng qua `readReplicas.persistence.existingClaim`, tự `pg_basebackup` từ primary. Xoá 2 StatefulSet trước Sync | Thực tế ~3.8 GB mỗi PVC (NFS không giới hạn 1Gi) → PVC Ceph 10Gi |
| 6 | Redis (`redis-ha`, Sentinel ×3) | **Ngoại lệ được duyệt**: tên template `redis-data` cố định trong chart → đổi `storageClass` + xoá StatefulSet (`--cascade=orphan`), rồi từng pod (replica trước, master cuối sau failover): xoá PVC NFS (`Retain` → PV + dữ liệu NFS giữ lại) + xoá pod → PVC mới trên Ceph, pod full-sync từ master | Không copy; luôn còn 2/3 node chạy |
| 7 | Kafka (Strimzi 0.46.1, KRaft ×3) | Online: `deleteClaim: false` → thêm JBOD volume `id: 1` `ceph-rbd` → chuyển `kraftMetadata` sang volume 1 → bật tạm Cruise Control, `KafkaRebalance` mode `remove-disks` → bỏ volume 0 khỏi CR | Rolling, RF=3/min ISR 2; PVC `data-0-*` giữ lại |
| 8 | Elasticsearch (ECK) | Thêm nodeSet mới `ceph-rbd`, ECK dời shard, bỏ nodeSet cũ | Chờ index cũ hết hạn (~12-30) để vừa capacity (< 70%) |

MinIO ngoài phạm vi (người dùng quyết định).

## 10. Đợt 5 — PostgreSQL

### 10.1 WHY và ảnh hưởng

`postgres-ha` là DB dùng chung: `fineract_default` 2.8 GB, `banking` 850 MB, `jira`, `noli`, `keycloak`, `kong`, `movie`, `aiops` (mốc 2026-12-20, `du` 3.9G mỗi pod dù PVC 1Gi). Trong lúc dừng (~5–10 phút): banking/fineract/jira/noli lỗi ghi-đọc, Keycloak không đăng nhập được, Kong (DB mode) vẫn proxy bằng config cache nhưng không đổi được cấu hình. App tự kết nối lại khi DB chạy.

### 10.2 WHAT

| | NFS (nguồn) | Ceph (đích, `wave5-postgres-pvcs.yaml`) | Cách |
|--|-------------|-------------|------|
| Primary | `data-postgres-ha-postgresql-primary-0` | `postgres-ha-primary-ceph` 15Gi | Copy, `primary.persistence.existingClaim` |
| Read replica | `data-postgres-ha-postgresql-read-0` | `postgres-ha-read-ceph` 15Gi (rỗng) | `readReplicas.persistence.existingClaim`; data dir rỗng → script Bitnami chạy `pg_basebackup` từ primary |

`existingClaim` bỏ `volumeClaimTemplates` (immutable) → xoá 2 StatefulSet trước Sync (như Harbor, Vault). PVC NFS do StatefulSet tạo, không nằm trong Git → không cần annotation. `helm template` 15.5.32 đã kiểm: 2 StatefulSet mount đúng claim, không còn template.

### 10.3 HOW

| Bước | Việc |
|------|------|
| 0 | Mốc: danh sách DB + kích thước, `count(*)` vài bảng banking, `pg_stat_replication` |
| 1 | Commit A: comment `automated` trong `infra/postgres.yaml`, kiểm `automated=` rỗng |
| 2 | Apply PVC (dry-run trước) |
| 3 | Dừng: `kubectl -n postgres delete sts postgres-ha-postgresql-read postgres-ha-postgresql-primary` (PVC giữ) |
| 4 | Copy primary bằng `rook-ceph-copy-pvc.sh` (`--timeout 1800`) |
| 5 | Commit B: `existingClaim` 2 PVC trong `values-postgres-ha.yaml`; kiểm Argo ở đúng revision → Sync ngay |
| 6 | Validation: primary mount `postgres-ha-primary-ceph`, mốc khớp; read replica `pg_basebackup` xong, `pg_stat_replication` có 1 replica `streaming`; app kết nối lại |
| 7 | Commit C (bật lại `automated`), xoá Job copy |

### 10.4 Rollback

Trước bước 5: commit C ngay (bật `automated`) → Argo tạo lại 2 StatefulSet với template cũ, gắn lại PVC NFS. Sau bước 5: revert commit B, xoá 2 StatefulSet, Sync → chạy lại trên NFS (ghi mới sau cutover mất).

### 10.5 Kết quả (2026-12-20)

Copy primary `VERIFY_OK` (8550 entries, 3.9 GiB, 55 s). Primary trên `/dev/rbd1`, read replica trên `/dev/rbd3` tự `pg_basebackup` (3.8G), `pg_is_in_recovery()=t`, `pg_stat_replication` 1 replica `streaming`. `count(*)` banking: `notifications` 3 436 493, `transfers` 1 195 790, `users` 2205; kích thước 12 DB khớp mốc (banking 851 MB, fineract_default 2803 MB). Không pod nào lỗi sau cutover. Downtime ~6 phút.

**Bài học:** `kubectl delete sts` với `terminationGracePeriodSeconds: 30` không đủ cho primary shutdown sạch → log "database system was not properly shut down", crash recovery 0.3 s (WAL đầy đủ nên không mất dữ liệu), nhưng **thống kê bị reset** (`n_live_tup` về 0) → đừng dùng `pg_stat_user_tables` làm mốc so sánh, dùng `count(*)`; sau cutover chạy `ANALYZE`. Lần sau với DB: `pg_ctl stop -m fast` trong pod (hoặc tăng grace period) trước khi xoá StatefulSet.

## 11. Đợt 6 — Redis (ngoại lệ xoá PVC, người dùng duyệt 2026-12-20)

### 11.1 WHY và ràng buộc

Chart Bitnami redis 20.6.2 (Sentinel, StatefulSet `redis-ha-node` ×3) cố định tên template `redis-data`, và 3 replica không dùng chung được `existingClaim`. StatefulSet chỉ tạo PVC từ template khi PVC chưa tồn tại → muốn pod dùng Ceph thì PVC NFS `redis-data-redis-ha-node-N` phải bị xoá. Ngoại lệ với quy tắc "không xoá PVC" được người dùng duyệt (decision log 2026-12-20); `nfs-csi` `reclaimPolicy: Retain` → PV chuyển `Released`, thư mục NFS giữ nguyên làm bản lưu.

Không copy: Redis replica rỗng khởi động sẽ full-sync từ master qua replication. Luôn còn 2/3 node chạy; client dùng Sentinel (`redis-ha:26379`) nên chỉ gián đoạn vài giây lúc failover master.

Mốc 2026-12-20: master `redis-ha-node-1`; mỗi node 54M (AOF bật), `dbsize` 12421/12421/12419; StatefulSet `persistentVolumeClaimRetentionPolicy` Retain/Retain, `RollingUpdate`.

### 11.2 HOW

| Bước | Việc |
|------|------|
| 1 | Commit A: comment `automated` trong `infra/redis.yaml`, kiểm `automated=` rỗng |
| 2 | Commit B: `storageClass: ceph-rbd` cho `global.defaultStorageClass`, `master/replica.persistence` → `volumeClaimTemplates` đổi (immutable) |
| 3 | `kubectl -n redis delete sts redis-ha-node --cascade=orphan` (pod vẫn chạy) → kiểm Argo ở đúng revision → Sync → StatefulSet mới (template pod không đổi nên không restart) nhận lại 3 pod |
| 4 | Từng replica (`node-0`, rồi `node-2`): `kubectl delete pvc redis-data-redis-ha-node-N --wait=false` → `kubectl delete pod redis-ha-node-N` → PVC mới trên `ceph-rbd`, pod full-sync; kiểm `master_link_status:up`, `dbsize` ≈ master |
| 5 | Master: `sentinel failover mymaster` → chờ master mới → làm như bước 4 với `node-1` |
| 6 | Validation: 3 PVC `ceph-rbd`, 1 master + 2 replica `up`, `dbsize` khớp, Sentinel cùng master; 3 PV NFS `Released` |
| 7 | Commit C (bật lại `automated`) |

### 11.3 Rollback

Trước bước 4: revert commit B, xoá StatefulSet `--cascade=orphan`, Sync. Sau bước 4: node đã chuyển không quay lại được PVC cũ bằng cách thông thường (PVC đã xoá); dữ liệu cũ vẫn ở PV `Released` (thư mục NFS) — khôi phục thủ công bằng cách xoá `claimRef` của PV và tạo PVC trỏ `volumeName`. Thực tế dữ liệu Redis luôn còn trên các node khác nhờ replication.

### 11.4 Kết quả (2026-12-20)

Xoá StatefulSet `--cascade=orphan` + Sync: StatefulSet mới `ceph-rbd`, revision giữ `redis-ha-node-55d8b56979`, 3 pod không restart. Chuyển `node-0` → `node-2` → `sentinel failover` (master sang `node-0`) → `node-1`; mỗi node Ready ~30 s, full-sync xong ngay. Cuối: 3 PVC `ceph-rbd`, master `node-0` + 2 replica `up`, `dbsize` 12361 cả 3 node, 3 Sentinel cùng master; 3 PV NFS cũ `Released`/`Retain` (`pvc-f943b885…`, `pvc-3df74ad3…`, `pvc-b909acb9…`). Client chỉ gián đoạn vài giây lúc failover.

Ghi chú: `/data` mới chỉ ~1.4M (RDB gọn từ full-sync) so với 54M trên NFS (`appendonlydir` tích luỹ). `dbsize` giảm theo thời gian (12421 → 12361) do key có TTL hết hạn, không phải mất dữ liệu — luôn so các node cùng thời điểm. `kubectl wait --for=delete pvc/…` timeout vì StatefulSet tạo ngay PVC mới cùng tên — bỏ bước này.

## 12. Đợt 7 — Kafka (Strimzi 0.46.1, KRaft)

### 12.1 WHY và cách

`npd-kafka` (KafkaNodePool `dual-role` ×3, controller + broker, Kafka 3.9.0, RF=3, `min.insync.replicas=2`) dùng chung cho banking và npd-shop. Strimzi đặt tên PVC cố định `data-<volumeId>-npd-kafka-dual-role-<n>` nên không copy offline được. Chuyển **online** bằng tính năng có sẵn của Strimzi 0.46.1 (đã đối chiếu tài liệu "Configuring KRaft metadata log storage" và "remove-disks mode"):

1. Thêm JBOD volume `id: 1` trên `ceph-rbd`, chuyển `kraftMetadata: shared` sang volume 1 (Strimzi rolling từng node, xoá metadata log cũ, tạo log mới và bắt kịp từ quorum), bật Cruise Control.
2. `KafkaRebalance` `mode: remove-disks` dời toàn bộ partition replica từ volume 0 sang volume 1 trên từng broker.
3. Bỏ volume 0 khỏi CR (rolling), tắt Cruise Control.

**Rủi ro an toàn dữ liệu:** `deleteClaim: true` đang bật trong `values.yaml` → nếu bỏ volume 0 mà chưa đổi thì Strimzi **xoá PVC NFS**. Commit B đặt `deleteClaim: false` cho cả hai volume trước mọi thay đổi khác.

Chart `npd-kafka` thêm `nodePool.storage.volumes` (danh sách JBOD đầy đủ, rỗng = giữ cấu hình cũ) và `cruiseControl.enabled/spec`; render với values hiện tại không đổi (đã so `helm template`).

### 12.2 HOW

| Bước | Việc |
|------|------|
| 0 | Mốc: `du` volume 0 mỗi broker, topic/partition, consumer group lag, `kafka-metadata-quorum describe --status`, Kafka CR `Ready` |
| 1 | Commit A: comment `automated` trong `infra/kafka.yaml` + thay đổi chart (no-op) |
| 2 | Commit B1: `helm.values` của Application: `volumes` = [id 0 `nfs-csi` `deleteClaim: false`, id 1 `ceph-rbd` 20Gi `deleteClaim: false` `kraftMetadata: shared`], `cruiseControl.enabled: true` → Sync → Strimzi rolling 3 node; chờ Kafka `Ready`, quorum đủ 3 voter, không partition under-replicated |
| 3 | Apply `KafkaRebalance` `remove-disks` (broker 0,1,2 volume 0) → chờ `ProposalReady` → approve → chờ `Ready`; kiểm `kafka-log-dirs` volume 0 không còn partition |
| 4 | Commit B2: `volumes` chỉ còn id 1, `cruiseControl.enabled: false` → Sync → rolling; PVC `data-0-*` giữ lại (`deleteClaim: false`) |
| 5 | Validation: 3 PVC `data-1-*` `ceph-rbd`, Kafka `Ready`, producer/consumer banking + npd-shop chạy, lag không tăng |
| 6 | Commit C: bật lại `automated` |

### 12.3 Rollback

Sau bước 2: Sync lại cấu hình cũ (chỉ volume 0, `kraftMetadata` trên 0) → rolling, metadata log tạo lại trên volume 0. Sau bước 3: `KafkaRebalance` `remove-disks` ngược (volume 1) trước khi bỏ volume 1. Không bao giờ bỏ một volume còn partition.

### 12.4 Sự cố bước 3 (2026-12-20): volume 0 offline trên cả 3 broker

**Bước 2 đạt:** Sync commit B1 (phải ghim revision `c91e0c3` vì Argo còn ở revision cũ) → rolling 3 node; `data-1-npd-kafka-dual-role-{0,1,2}` trên `ceph-rbd`, `__cluster_metadata` trên volume 1, Cruise Control 1/1, Kafka `Ready`, under-replicated 0.

**Bước 3 lỗi:** proposal 195 lần dời trong broker, 0 lần dời giữa broker. Approve lúc 16:26:40Z, Cruise Control dời song song trên cả 3 broker. Sau ~3 phút (~16:29:56Z), cả 3 broker báo `KafkaStorageException: Log directory /var/lib/kafka/data-0/kafka-log<N> is offline`. Cruise Control dừng thực thi (`DISK_FAILURE`, NPE `getCurrentReplicaLogDir() is null`), `KafkaRebalance` `NotReady`.

**Nguyên nhân:** sau khi bản sao trên volume 1 bắt kịp, Kafka đổi tên thư mục cũ thành `*-delete` rồi xoá. Trên NFS, file bị xoá khi còn handle mở được client NFS đổi thành `.nfs*` (silly rename), nên xoá thư mục thất bại (thấy 2 file `.nfs*` trong `__consumer_offsets-45-delete` mỗi broker). Kafka coi lỗi IO này là hỏng đĩa và đưa **toàn bộ log dir** offline. Vì cả 3 broker cùng mất volume 0, các partition còn trên volume 0 chỉ còn ISR 1 hoặc không có leader → dưới `min.insync.replicas=2`, **producer `orders.events`/`payments.events` không ghi được** từ ~16:30Z đến khi khôi phục xong. Riêng `orders.events-3` (đã dời xong sang volume 1) vẫn ISR 3.

**Khôi phục:** restart từng broker (0 → 1 → 2), mỗi broker chờ `Ready` + 90 s rồi kiểm không có `is offline`, không còn `*-delete`, không còn `.nfs*`. Khi process cũ chết, handle được giải phóng nên lúc khởi động Kafka xoá được các thư mục `*-delete`. Kết quả: 10/10 partition orders/payments có leader, mọi partition ISR 3, Kafka `Ready`, pod banking/shop bình thường. Không mất dữ liệu đã ghi trước sự cố (RF 3, bản trên volume 0 còn nguyên).

**Bài học:**

- Dời partition trong broker trên NFS không an toàn khi broker đang chạy: bước xoá thư mục cũ có thể đưa cả volume offline. Đây là hành vi của Kafka với lỗi IO, không phải lỗi Ceph.
- Không bao giờ để Cruise Control dời song song trên mọi broker cùng lúc với nguồn là NFS: một lỗi lặp lại trên cả 3 broker là mất ISR toàn cụm.
- Giới hạn ảnh hưởng ở một broker: RF 3 + `min.insync.replicas=2` chịu được đúng một broker mất volume.

### 12.5 Cách làm tiếp (đã duyệt 2026-12-20)

Xoá `KafkaRebalance` `wave7-remove-nfs-disks` (chỉ là CR, không xoá dữ liệu). Mỗi lần chỉ một broker: `manifests/rook-ceph/migration/wave7-kafka-rebalance-broker<N>.yaml` (`remove-disks` broker N, volume 0, `concurrentIntraBrokerPartitionMovements: 2`). Nếu volume 0 của broker N offline, hai broker còn lại giữ ISR 2 (≥ `min.insync.replicas`) nên client không gián đoạn; restart broker N để Kafka xoá `*-delete` khi khởi động, rồi tạo lại `KafkaRebalance` cho phần còn lại. Chỉ sang broker kế tiếp khi broker N: volume 0 hết partition, under-replicated 0, không còn `*-delete`.

**Lần thử broker 0 (17:11Z):** dời được 6/58 partition rồi `data-0` của broker 0 lại offline sau ~70 s (lúc xoá thư mục `*-delete` đầu tiên). Hai broker còn lại không ảnh hưởng, nhưng mỗi vòng chỉ dời ~6 partition → ~30 vòng restart cho cả cụm.

**Bổ sung — hoãn xoá thư mục cũ:** mã nguồn Kafka 3.9 (`LogManager.deleteLogs`) xoá thư mục `*-delete` sau `currentDefaultConfig.fileDeleteDelayMs`, lấy từ cấu hình broker `log.segment.delete.delay.ms` (cập nhật động, không cần restart). Đặt `log.segment.delete.delay.ms: "604800000"` (7 ngày) trong `kafka.config` của Application `infra-kafka` → Kafka chỉ đổi tên thư mục cũ, không xoá trên NFS khi đang chạy. Thư mục `*-delete` nằm lại trên PVC NFS volume 0 (giữ nguyên vì `deleteClaim: false`) và được bỏ cùng volume 0 ở commit B2; commit B2 cũng bỏ cấu hình này. Tác dụng phụ: segment hết hạn retention cũng chờ 7 ngày mới xoá (dữ liệu Kafka ~100M/broker, không đáng kể).

**Kết quả (2026-12-20):** Strimzi cập nhật động cả 3 broker (không restart). Broker 0 (51 lần dời, 17:23–17:32Z), broker 1, broker 2 (58 lần dời mỗi broker, xong 18:01Z): `data-0` còn 0 partition, `data-1` 130 partition, thư mục `*-delete` nằm lại trên `data-0`, 0 file `.nfs*`, 0 log dir offline, under-replicated 0 suốt quá trình (~6 partition/phút).

**Bỏ volume 0 — tách hai commit:**

| Commit | Thay đổi | Lý do |
|--------|----------|-------|
| B2 | `volumes` chỉ còn id 1, `cruiseControl.enabled: false`; giữ `log.segment.delete.delay.ms` | Strimzi rolling từng node, pod mới không gắn `data-0` |
| B3 | Bỏ `log.segment.delete.delay.ms` (cập nhật động) | Chỉ sau khi `data-0` không còn gắn trên broker nào; nếu bỏ sớm, broker đang gắn `data-0` sẽ xoá thư mục `*-delete` trên NFS sau 60 s và offline lại |

B3 gộp với commit C (bật lại `automated: {prune: false, selfHeal: false}` như trước đợt 7) vì cả hai đều không rolling.

**Kết quả B2 (2026-12-20):** rolling 3 node, Kafka `Ready`; mỗi pod chỉ gắn `data-1-npd-kafka-dual-role-N` (`ceph-rbd`), `/var/lib/kafka` chỉ còn `data-1` (130 partition), under-replicated 0, offline 0; 3 PVC `data-0-*` (`nfs-csi`) vẫn `Bound`; banking/shop bình thường.

**Kết quả B3 + C (`738182d`):** Argo `Synced`/`Healthy`, `automated` bật lại, deployment Cruise Control đã bị Strimzi xoá. Nhưng rolling B2 chạy khi cấu hình delay còn trong CR, nên 3 pod khởi động với `log.segment.delete.delay.ms=604800000` trong file tĩnh `/tmp/strimzi.properties`. B3 chỉ gỡ được bản dynamic, broker quay về giá trị tĩnh 7 ngày, và Strimzi lặp "unsetting back to default" mỗi lượt reconcile (2 phút). Sửa bằng `kubectl -n kafka annotate strimzipodset npd-kafka-dual-role strimzi.io/manual-rolling-update=true` (rolling tuần tự, an toàn vì `data-0` đã gỡ). Sau rolling: file tĩnh không còn cấu hình delay, under-replicated 0, offline 0, Kafka `Ready`.

**Bài học:** cấu hình broker đặt qua CR vừa là dynamic vừa nằm trong file tĩnh của pod. Gỡ khỏi CR sau một lần rolling thì phải rolling thêm lần nữa; muốn tránh, gỡ cấu hình trong cùng commit gây rolling khi điều kiện an toàn cho phép.

Trước B2: xoá 3 `KafkaRebalance` (Cruise Control tắt thì CR không còn ý nghĩa). PVC `data-0-npd-kafka-dual-role-*` (NFS, gồm cả thư mục `*-delete`) giữ lại để rollback, dọn ở bước quyết định cuối cùng về NFS.

## 13. Bỏ hẳn NFS (duyệt 2026-12-20)

### 13.1 WHY và quyết định

Người dùng sẽ xoá VM NFS (`npd-storage`, 10.100.1.180) và **không cần backup** dữ liệu trên đó. Mọi thứ còn phụ thuộc NFS phải chuyển hoặc bỏ trước khi tắt server, nếu không pod đang mount NFS sẽ treo (mount `hard`).

| Hạng mục | Quyết định |
|----------|-----------|
| MinIO (`minio/minio`, ~53 GB phim cinehome) | Chuyển sang Ceph (PVC mới ~80Gi), dừng MinIO lúc copy |
| Elasticsearch (~127 GB log/trace) | Bỏ dữ liệu trace cũ, chuyển phần còn lại sang nodeSet mới trên `ceph-rbd` |
| StorageClass mặc định | `ceph-rbd` thay `nfs-csi` (bỏ quy tắc "không đổi default SC" theo yêu cầu người dùng) |
| 16 PVC NFS cũ (đã thay bằng PVC Ceph) + 3 PV Redis `Released` | Xoá PVC và PV (`Retain` → dữ liệu nằm lại trên server, mất khi xoá VM) |
| `nfs-csi`, `csi-driver-nfs`, scrape/alert NFS server | Gỡ khỏi Git và cluster sau cùng |

### 13.2 HOW

| Giai đoạn | Việc | Ảnh hưởng |
|-----------|------|-----------|
| 1 | Git: default SC → `ceph-rbd`; các `storageClass: nfs-csi` không còn tác dụng (Harbor, Jenkins, Grafana, Postgres — đều dùng `existingClaim`) → `ceph-rbd` | Không render khác; PVC hiện có không đổi |
| 2 | Kiểm không pod nào dùng 16 PVC NFS cũ → xoá PVC → xoá PV (+ 3 PV Redis `Released`) | Không ứng dụng nào mount |
| 3 | MinIO: commit A (tắt `automated`) → PVC `minio-data-ceph` → dừng → copy (`rook-ceph-copy-pvc.sh`) → commit B `existingClaim` → commit C | MinIO dừng trong lúc copy 53 GB |
| 4 | Elasticsearch: xoá data stream trace cũ (người dùng đồng ý bỏ) → nodeSet mới `storageClassName: ceph-rbd` → ECK dời shard còn lại online rồi bỏ node cũ | Không dừng; log/trace cũ mất |
| 5 | Xoá PVC NFS của MinIO và ES; gỡ `csi-driver-nfs`, StorageClass `nfs-csi`, `scrape-nfs-server.yaml`, alert `NfsServer*`, `nfs` trong `gitops-env.yaml` | Sau đó người dùng tắt VM NFS |

### 13.3 Kết quả

**Giai đoạn 1:** default SC `ceph-rbd`. App `storage-rook-ceph-storageclasses` không auto-sync → giữa hai lần sync cluster **không có default SC** (PVC không ghi SC sẽ `Pending`) — lần sau sync app này trước rồi mới gỡ default khỏi `nfs-csi`. Sửa `harbor.yaml` làm Harbor render lại và restart core/jobservice/registry (~2 phút gián đoạn): mọi thay đổi `harbor.yaml` đều gây restart.

**Giai đoạn 3 (MinIO):** commit A, PVC `minio-data-ceph` 80Gi, dừng 18:53Z, copy 53 GB / 292134 mục trong 1494 s, md5 145898 file `VERIFY_OK`. Sự cố quy trình: commit B được push và Sync **trong lúc copy đang chạy** — Argo đổi deployment sang `minio-data-ceph` và scale lên 1; đã scale lại 0 ngay, không pod MinIO nào kịp tạo (copy pod là pod duy nhất mount PVC), hook `minio-bucket-init` chờ 15 h. Chỉ scale lên sau `VERIFY_OK`. MinIO chạy lại 10:32Z hôm sau (gián đoạn ~15,5 h do chờ người vận hành, copy chỉ ~25 phút): `/dev/rbd6` 53G/79G, `health=200`. Commit C bật lại `automated`.

**Giai đoạn 4 (Elasticsearch) — số liệu:** 127,8 GB, trong đó 3 backing index trace từ trước khi đổi ILM 2 ngày: `.ds-traces-apm-default-2026.12.07-000005` (50 GB), `…2026.12.12-000007` (50 GB), `…2026.12.17-000009` (18,1 GB). Xoá 3 index này (không phải write index) còn ~10 GB → nodeSet `default` (`nfs-csi` 50Gi) đổi tên thành `ceph` (`ceph-rbd` 30Gi); ECK tạo node mới, dời shard, xoá node cũ và PVC NFS (`volumeClaimDeletePolicy` mặc định), PV `Retain` còn lại `Released`.

**Giai đoạn 4 — kết quả (2026-12-21):** xoá 3 index (write index `…2026.12.20-000011` không bị đụng), còn 9,7 GB. ECK dời 186 shard sang `es-es-ceph-0` trong ~15 phút (10:45–10:59Z), không dừng ghi log; trong lúc 2 node, 52–56 replica của index `auto_expand_replicas` tạm `UNASSIGNED` (node cũ bị exclude), hết khi về 1 node. Kết quả: `green`/`Ready`, 1 node, PVC `elasticsearch-data-es-es-ceph-0` 30Gi `ceph-rbd`; PVC NFS bị ECK xoá, PV `pvc-268ca313…` `Released`.

**Giai đoạn 5 — Git (commit D):** xoá `argocd/applications/platform/csi-driver-nfs.yaml`, `manifests/base/storageclass.yaml`, `manifests/monitoring/scrape-nfs-server.yaml`; bỏ nhóm alert `infra.nfs` trong `rules-infra.yaml`; `gitops-env.yaml` `storageClass: ceph-rbd`, bỏ khối `nfs`. App cha và app con đều `prune: false` → các object trên cluster (Application `platform-csi-driver-nfs`, StorageClass `nfs-csi`, ScrapeConfig `nfs-server`) phải xoá tay sau khi không còn PV `nfs-csi`. Dashboard `npd-movie.json` còn panel NFS (không còn dữ liệu) — dọn riêng.

**Giai đoạn 5 — kết quả (2026-12-21):** mọi PVC/PV `nfs-csi` đã xoá (`NO_NFS_PV_PVC`). Lần xoá tay đầu tiên chạy **trước khi push** commit D → `selfHeal` của app cha/`platform-k8s-base`/`observability-monitoring-config` tạo lại Application, SC và ScrapeConfig ngay. Bài học: với app `selfHeal`, phải push + hard refresh và thấy `REV` mới **trước** khi xoá tay object đã bỏ khỏi Git. Sau khi push `af2f45a`: Application `platform-csi-driver-nfs` (cascade), SC `nfs-csi`, ScrapeConfig `nfs-server` đã hết; chỉ còn CSIDriver `rook-ceph.rbd.csi.ceph.com`, SC `ceph-rbd (default)`/`ceph-rbd-test`; Ceph `HEALTH_OK`.

**Acceptance:** `kubectl get pv,pvc -A` không còn `nfs-csi`; không pod nào mount NFS (`findmnt -t nfs4` trên mọi node rỗng); default SC `ceph-rbd`; ứng dụng chạy bình thường; Ceph `HEALTH_OK`, dưới `nearfull`.

**Rollback:** trước giai đoạn 5, NFS server và PV còn nguyên. Sau khi xoá VM thì không có rollback (đã chấp nhận).
