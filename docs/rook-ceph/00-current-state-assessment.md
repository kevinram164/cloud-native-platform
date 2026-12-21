# Phase 0 — Đánh giá hiện trạng (Current State Assessment)

| Mục | Giá trị |
|-----|---------|
| Ngày thu thập | 2026-12-19 |
| Phạm vi | Repository `cloud-native-platform` (+ các repo lab trong workspace), cụm kubeadm `npd-k8s` (context `kubernetes-admin@kubernetes`), thông tin ESXi do người vận hành cung cấp |
| Phương pháp | Chỉ đọc: đọc source, `kubectl get/top`, `kubectl get --raw .../configz`, kubelet stats summary, `helm search/show` (chỉ cập nhật cache Helm cục bộ). **Không** thay đổi gì trên cụm, ESXi hay NFS server |
| Trạng thái | Chờ phê duyệt trước Phase 1 |

Ký hiệu độ tin cậy: **[XM]** đã xác minh trực tiếp trên cụm/repo; **[CC]** do người vận hành cung cấp, chưa xác minh; **[CX]** chưa xác minh, cần bổ sung.

---

## 1. Tóm tắt điều hành

1. **Cụm Kubernetes tương thích Rook mới nhất.** Kubernetes v1.34.12, Ubuntu 24.04.5, kernel 6.8, containerd 2.2.1 đều nằm trong yêu cầu của Rook v1.21.4 (hỗ trợ K8s v1.32–v1.37) và Ceph v20.2.4 (Tentacle). **[XM]**
2. **Dung lượng là giới hạn lớn nhất.** NFS hiện dùng **255.3 GiB thực tế** (390.1 GiB tổng, còn 118 GiB); PVC đã cấp phát 470 GiB. Cụm Ceph 3 × 200 GB với replica 3 chỉ có **~200 GB khả dụng lý thuyết, ~140 GB nên dùng**. → **Không thể chuyển toàn bộ dữ liệu NFS sang Ceph**; chỉ chuyển có chọn lọc (DB, Vault, Jenkins, …) cho tới khi mở rộng dung lượng. **[XM]**
3. **8 GB RAM/storage node không đủ** cho OSD + MON + MGR + MDS + DaemonSet hệ thống khi recovery. Tối thiểu 12 GB, khuyến nghị 16 GB (chi tiết mục 7). Host ESXi còn ~131 GB RAM trống nên khả thi. **[CC]**
4. **Datastore placement đề xuất làm datastore1 và datastore4 còn < 20% trống** sau khi tạo VM. Cần giảm data disk xuống ~150 GB hoặc đổi placement (mục 8). Chưa xác minh loại đĩa và ánh xạ datastore → đĩa vật lý. **[CC]/[CX]**
5. **Không có physical HA.** Một host ESXi, một NIC vật lý. Ceph chỉ chịu được lỗi **một storage VM**, không chịu được lỗi host, lỗi RAID/controller chung, hay lỗi NIC.
6. **Chưa có cơ chế backup/snapshot nào trên cụm**: không có Velero, không có CRD `snapshot.storage.k8s.io` và snapshot-controller. Đây là prerequisite cho VolumeSnapshotClass. **[XM]**
7. **Rủi ro GitOps cần xử lý ngay**: Application `platform-app-of-apps-dev-k8s` đang auto-sync thư mục `argocd/applications/platform/`. Trong working tree có các file Rook chưa commit từ lần làm việc trước, cấu hình **trái với yêu cầu hiện tại** (đặt OSD trên worker ứng dụng, `deviceFilter: ^sdb$`, Rook v1.18). **Không được commit/push các file này** (mục 11).
8. **Cilium v1.16.0 đã hết hỗ trợ** và chưa từng được e2e test với K8s 1.34 (Cilium stable hiện tại 1.20.x test K8s 1.33–1.36). Không chặn Rook nhưng là rủi ro nền tảng; cilium-agent trên master đã restart 91 lần. **[XM]**

---

## 2. Repository

### 2.1 Cấu trúc liên quan **[XM]**

Workspace `D:\Tai-lieu\LPI-DOCKER-K8S\OCP` chứa nhiều repo độc lập. Repo vận hành cụm là **`cloud-native-platform`** (remote `github.com/kevinram164/cloud-native-platform`, nhánh `main`).

```text
cloud-native-platform/
├── docs/                                   # tài liệu chung (FINERACT, INSTANA, …) → đặt docs/rook-ceph/ ở đây
└── phase9-gitops-platform/
    ├── K8S-DEPLOY-GUIDE.md                 # hướng dẫn dựng cụm kubeadm (cụm dựng thủ công)
    ├── bootstrap/BOOTSTRAP.md
    └── environments/dev-k8s/               # môi trường của cụm này
        ├── appproject.yaml                 # AppProject "platform" (whitelist repo/namespace/cluster resources)
        ├── apply-argocd.sh                 # bootstrap theo STAGE=platform|infra|observability|all
        ├── gitops-env.yaml                 # IP node, domain, storageClass
        ├── argocd/
        │   ├── app-of-apps.yaml            # root (include "*-app-of-apps.yaml") — CHƯA được apply
        │   └── applications/
        │       ├── platform-app-of-apps.yaml       → platform/   (auto-sync, selfHeal)
        │       ├── infra-app-of-apps.yaml          → infra/
        │       └── observability-app-of-apps.yaml  → observability/
        ├── manifests/<component>/          # manifest thuần (base, monitoring, elastic, …)
        ├── values/values-*.yaml            # Helm values, dùng multi-source `$values`
        └── scripts/                        # script vận hành (bash, comment tiếng Việt)
```

Convention quan sát được:

- Application tên `<group>-<component>`, label `app.kubernetes.io/part-of: phase9-gitops`, `syncPolicy.automated.prune: false`, `selfHeal: true`, sync-wave theo annotation.
- Helm chart ngoài: hoặc `values:` inline, hoặc multi-source (`ref: values` + `$values/.../values/values-<name>.yaml`).
- Mỗi group có `*-app-of-apps.yaml` riêng, được apply thủ công qua `apply-argocd.sh`.

### 2.2 Terraform, Ansible, bootstrap **[XM]**

| Hạng mục | Kết quả |
|----------|---------|
| Terraform VMware (`hashicorp/vsphere`) | **Không có** trong toàn bộ workspace. Chỉ có Terraform bài lab AWS (`k8s-lab/LPI/Day18`). Phase 2 đã được loại khỏi phạm vi → sẽ cung cấp hướng dẫn tạo VM thủ công |
| Ansible cho kubeadm/containerd | **Không có**. `k8s-lab/ANSIBLE/infra-stack/roles` chỉ có role cho docker, nfs, harbor, jenkins, … (repo lab khác) |
| Script bootstrap kubeadm | Chỉ có script học tập trong `k8s-lab/KUBERNETES/Kubernetes_prepare/...` — không phải nguồn dựng cụm hiện tại. Cụm được dựng thủ công theo `K8S-DEPLOY-GUIDE.md` |
| Rook/Ceph | Không có trong `main`. Có file chưa commit (mục 11) |

→ Ansible cho storage node phải viết mới. Đề xuất đặt tại `cloud-native-platform/infrastructure/ansible/storage-nodes/` (cần xác nhận, mục 13).

### 2.3 Công cụ trên máy vận hành **[XM]**

`kubectl` v1.32.0 (lệch 2 minor so với server v1.34 — ngoài skew hỗ trợ ±1, nên nâng lên 1.34), `helm`, `terraform` có sẵn; **không có `ansible`** trên máy Windows này → cần control node Linux/WSL để chạy Ansible.

---

## 3. Cụm Kubernetes

### 3.1 Phiên bản và cấu hình **[XM]**

| Thành phần | Giá trị |
|-----------|---------|
| Kubernetes (API server, kubeadm) | v1.34.12 |
| kubelet | v1.34.12 (npd-worker05: v1.34.13) |
| OS / kernel | Ubuntu 24.04.5 LTS / 6.8.0-146-generic (tất cả node) |
| Container runtime | containerd 2.2.1 |
| kubelet | `cgroupDriver: systemd`, `failSwapOn: true`, **không có `systemReserved`/`kubeReserved`**, `evictionHard memory.available=100Mi` |
| kubeadm networking | `podSubnet: 172.24.0.0/16`, `serviceSubnet: 10.96.0.0/12`, `dnsDomain: cluster.local` |
| Cilium | v1.16.0 (Helm), `ipam: cluster-pool`, `cluster-pool-ipv4-cidr: 10.0.0.0/8` (/24 mỗi node), `routing-mode: tunnel`, `tunnel-protocol: vxlan`, `kube-proxy-replacement: false` (kube-proxy đang chạy), Hubble bật |
| Ingress | HAProxy Ingress 3.1.14, IngressClass `haproxy`, chạy trên `npd-route` |
| Argo CD | v3.5.3 |
| Monitoring | kube-prometheus-stack: Prometheus v3.9.1 (retention 7d / 18GB), prometheus-operator v0.88.1, kube-state-metrics v2.18.0, Grafana; `serviceMonitorSelector`, `ruleSelector`, namespace selectors đều `{}` → tự nhận ServiceMonitor/PrometheusRule mọi namespace |
| Logging/APM | ECK (Elasticsearch 1 node, Kibana, APM), Fluent Bit, OTel Collector |
| Khác | Instana agent, Strimzi Kafka, Kong, Vault + Agent Injector, Keycloak |
| PriorityClass | Chỉ có `system-cluster-critical`, `system-node-critical` |
| PodSecurity | Chỉ `ai-security-lab` gắn `enforce=baseline`; các namespace khác không gắn nhãn |

Lưu ý mạng: Cilium cấp IP pod từ `10.0.0.0/8` (thực tế `10.0.x.0/24`), **không dùng** `podSubnet 172.24.0.0/16` của kubeadm (podCIDR trên Node object là 172.24.x.0/24 nhưng không có tác dụng). Dải `10.0.0.0/8` về lý thuyết bao trùm subnet node `10.100.1.0/24` và service `10.96.0.0/12`; hiện chưa xung đột vì cluster-pool cấp tuần tự từ `10.0.0.0/24`, nhưng cần ghi nhận khi thiết kế mạng Ceph.

### 3.2 Node, label, taint, tài nguyên **[XM]**

| Node | IP | vCPU | RAM | Root FS | Label đặc biệt | Taint | RAM đang dùng |
|------|----|-----:|----:|--------:|----------------|-------|--------------:|
| npd-master | 10.100.1.110 | 4 | 7.7 GiB | 116 GiB | control-plane | `node-role.kubernetes.io/control-plane:NoSchedule` | 30% |
| npd-route | 10.100.1.46 | 2 | 3.7 GiB | 56 GiB | `ingress=yes`, `node-role.kubernetes.io/ingress=true`, `node-type=route` | `ingress=only:NoSchedule` | 26% |
| npd-worker01 | 10.100.1.121 | 6 | 15.7 GiB | 116 GiB | — | — | 44% |
| npd-worker02 | 10.100.1.122 | 6 | 15.7 GiB | 116 GiB | `workertype=monitor` | — | 52% |
| npd-worker03 | 10.100.1.123 | 6 | 15.7 GiB | 116 GiB | — | — | 54% |
| npd-worker04 | 10.100.1.124 | 6 | 15.7 GiB | 116 GiB | — | — | 50% |
| npd-worker05 | 10.100.1.125 | 6 | 15.6 GiB | **20 GiB** | `workertype=ai` | `workload=ai:NoSchedule` | 10% |

**Khác biệt với mô tả ban đầu**: yêu cầu ghi "3 Application Worker Nodes", thực tế có **5 worker** (worker05 tham gia 7 ngày trước, dành cho AI và có taint). Tổng vCPU của 7 node K8s là 36.

### 3.3 DaemonSet và khả năng chịu taint mới **[XM]**

Taint đề xuất `dedicated=storage:NoSchedule` chỉ ảnh hưởng pod không có toleration phù hợp. Dựa trên số pod DESIRED so với 7 node (3 node đang có taint):

| DaemonSet | Desired/7 node | Chạy trên storage node có taint? |
|-----------|---------------:|------------------------------|
| kube-system/cilium (toleration `operator: Exists`) | 7 | Có |
| kube-system/cilium-envoy | 7 | Có (đã chạy trên node có taint) |
| kube-system/kube-proxy | 7 | Có |
| kube-system/csi-nfs-node | 7 | Có |
| monitoring/node-exporter | 7 | Có |
| observability/fluent-bit | 7 | Có |
| instana-agent/instana-agent | **4** | **Không** — không chạy trên master/route/worker05; sẽ không chạy trên storage node nếu không thêm toleration |
| haproxy-ingress | 1 | Không (nodeSelector `ingress=yes`) — đúng mong muốn |

Kết luận: các DaemonSet hệ thống cần thiết đều tolerate mọi taint. Chỉ Instana agent cần quyết định có thêm toleration hay không (mục 13). Sẽ xác minh lại từng toleration cụ thể ở Phase 4 trước khi gắn taint.

### 3.4 StorageClass, CSI, snapshot, backup **[XM]**

| Hạng mục | Hiện trạng |
|----------|-----------|
| StorageClass | Chỉ `nfs-csi` (**default**), provisioner `nfs.csi.k8s.io`, `10.100.1.180:/shares/registry`, `subDir ${namespace}/${pvc}`, `Retain`, `Immediate`, expansion bật, mount `nfsvers=4.1,hard,timeo=600`. Quản lý bởi Application `platform-k8s-base` |
| CSIDriver | Chỉ `nfs.csi.k8s.io` (csi-driver-nfs 4.11.0, controller 2 replica) |
| VolumeAttachment | 0 (NFS CSI không cần attach) |
| CRD snapshot (`snapshot.storage.k8s.io`) | **Không có**; không có snapshot-controller |
| Velero / CRD backup | **Không có** |
| Rook/Ceph CRD | Không có |
| Backup hiện có | Chỉ thủ công: `scripts/nfs-reuse-prepare.sh --backup` (tar Vault + DB trên NFS server). MinIO có bucket `backups` nhưng chưa thấy job backup định kỳ **[CX]** |

### 3.5 PV/PVC trên NFS **[XM]**

21 PVC, tất cả `nfs-csi`, `RWO`, `Filesystem`, `Retain`, Bound. Tổng cấp phát **470 GiB**.

| Namespace | PVC | Yêu cầu | Workload | Node đang chạy |
|-----------|-----|--------:|----------|----------------|
| minio | minio | 200Gi | Deployment minio | worker01 |
| observability | elasticsearch-data-es-es-default-0 | 50Gi | ECK StatefulSet `es-es-default` | worker02 |
| platform | harbor-registry | 30Gi | Deployment harbor-registry | worker03 |
| platform | database-data-harbor-database-0 | 2Gi | STS harbor-database | worker03 |
| platform | data-harbor-redis-0 | 1Gi | STS harbor-redis | worker04 |
| platform | harbor-jobservice | 1Gi | Deployment harbor-jobservice | — |
| platform | jenkins | 8Gi | STS jenkins | — |
| kafka | data-0-npd-kafka-dual-role-{0,1,2} | 3 × 20Gi | Strimzi KafkaNodePool (StrimziPodSet) | worker01/03/04 |
| redis | redis-data-redis-ha-node-{0,1,2} | 3 × 20Gi | STS redis-ha-node (Bitnami redis 20.6.2, Redis 7.4.2) | worker04/01/03 |
| postgres | data-postgres-ha-postgresql-{primary,read}-0 | 2 × 1Gi | STS (Bitnami postgresql 15.5.32, PostgreSQL 16.4.0) | worker02/01 |
| rabbit | rabbitmq-data | 8Gi | STS rabbitmq | — |
| vault | data-vault-0 | 2Gi | STS vault (file storage) | — |
| monitoring | prometheus-…-0 | 20Gi | Prometheus CR | — |
| monitoring | alertmanager-…-0 | 1Gi | Alertmanager CR | — |
| monitoring | kube-prometheus-stack-grafana | 5Gi | Deployment grafana | — |
| ai-security-lab | ollama-models | 20Gi | Ollama (repo AI Security Lab) | — |

**Dung lượng thực tế**: kubelet chỉ thấy dung lượng của cả export NFS (mọi PVC cùng một filesystem): **255.3 GiB used / 390.1 GiB, còn 118 GiB (65%)**. Dung lượng thật **theo từng PVC chưa xác minh** **[CX]** — cần chạy read-only trên NFS server: `du -sh /shares/registry/*/*` (script `nfs-reuse-prepare.sh` ở chế độ mặc định chỉ đọc và in sẵn bảng này). Con số 255 GiB có thể gồm cả thư mục cũ của cụm OCP.

**Workload trong danh sách mục tiêu nhưng chưa tồn tại trên cụm**: MongoDB, Wazuh Indexer, OpenSearch, Vector Database. **[XM]** Đây là các workload tiêu tốn dung lượng/IOPS lớn; cần đưa vào capacity planning trước khi triển khai lên Ceph.

### 3.6 NetworkPolicy **[XM]**

15 NetworkPolicy (argocd, kafka/Strimzi, postgres, redis, ai-security-lab), 0 CiliumNetworkPolicy/ClusterwideNetworkPolicy. Không có policy default-deny toàn cụm → namespace `rook-ceph` mới không bị chặn; ngược lại cần cân nhắc policy cho `rook-ceph` ở Phase 1. Policy của postgres/redis chỉ giới hạn ingress vào pod ứng dụng, không ảnh hưởng traffic kernel RBD/CephFS (đi từ host network của node).

---

## 4. Hạ tầng VMware **[CC]**

| Thông số | Giá trị cung cấp | Ghi chú |
|----------|------------------|---------|
| ESXi | 8.0.2, 10.100.1.11 | Một host duy nhất |
| CPU | Xeon E5-2695 v4, 18 core / 36 thread, 37.71 GHz; đang dùng 19.58 GHz (52%) | Riêng 7 VM K8s đã chiếm 36 vCPU; tổng vCPU 13 VM **[CX]** |
| RAM | 255.9 GB; dùng 124.02 GB; trống 131.88 GB | Đủ cho +24 GB (8 GB × 3) hoặc +48 GB (16 GB × 3) |
| NIC vật lý | **1** | Tốc độ (1/10 GbE) **[CX]**. Traffic giữa các VM trên cùng vSwitch không ra NIC vật lý, nhưng traffic tới NFS/ngoài và mọi traffic quản trị dùng chung một NIC |
| Datastore | 4 × VMFS 6 (bảng dưới) | Theo cung cấp, cả 4 là SSD **[CX]**; ánh xạ tới đĩa/RAID vật lý **[CX]** |
| vCenter | Chưa rõ có hay không **[CX]** | Ảnh hưởng cách clone template |
| Golden template | Chưa rõ **[CX]** | |

| Datastore | Capacity | Available | % trống hiện tại | Dùng cho storage node? |
|-----------|---------:|----------:|-----------------:|-----------------------|
| datastore1 | 617 GB | 339.35 GB | 55.0% | Đề xuất (storage01) |
| datastore2 | 745 GB | 95 GB | 12.8% | **Loại trừ** |
| datastore3 | 745 GB | 476.33 GB | 63.9% | Đề xuất (storage02) |
| datastore4 | 953.75 GB | 397.96 GB | 41.7% | Đề xuất (storage03) |

Điều chưa thể giả định: datastore khác nhau **không** đồng nghĩa đĩa vật lý khác nhau. Nếu cả 4 datastore là LUN trên cùng một RAID controller/array, lỗi controller sẽ làm mất cả 3 OSD cùng lúc → mất dữ liệu Ceph dù replica 3.

Lệnh **read-only** cần chạy trên ESXi (SSH) để xác minh:

```bash
esxcli storage vmfs extent list                 # datastore → device (naa.*) + partition
esxcli storage core device list                 # Is SSD, Model, Size, Is Local, Queue depth
esxcli storage core adapter list                # controller (RAID/HBA) mỗi device
esxcli network nic list                         # tốc độ NIC vật lý
esxtop                                          # %RDY CPU, DAVG/KAVG/GAVG latency đĩa (chụp ~5 phút giờ cao điểm)
vim-cmd vmsvc/getallvms                         # 13 VM, tổng vCPU/RAM
```

Đồng thời cần biết **dung lượng provisioned** của từng datastore (thin provisioning có thể làm "available" giảm theo thời gian).

---

## 5. Ma trận tương thích (nguồn chính thức)

Nguồn: [Rook Maintenance and Support](https://rook.io/docs/rook/latest-release/Getting-Started/maintenance-and-support/), [Rook Prerequisites](https://rook.io/docs/rook/latest-release/Getting-Started/Prerequisites/prerequisites/), [Rook releases](https://github.com/rook/rook/releases), [Cilium K8s compatibility](https://docs.cilium.io/en/stable/network/kubernetes/compatibility/), Helm repo `https://charts.rook.io/release` và `https://ceph.github.io/ceph-csi-operator`.

| Thành phần | Hiện tại / đề xuất | Yêu cầu chính thức | Kết luận |
|-----------|--------------------|--------------------|----------|
| Rook | **Đề xuất v1.21.4** (phát hành 2026-12-09, mới nhất) | Chỉ 2 minor mới nhất được bảo trì: 1.21, 1.20 | OK. Không dùng 1.18 (hết bảo trì) |
| Kubernetes | v1.34.12 | Rook 1.21: v1.32–v1.37 | OK |
| Ceph | **Đề xuất v20.2.4 Tentacle** (mặc định của chart 1.21.4) | Rook 1.21: Squid v19.2.0+, Tentacle v20.2.1+; **tránh v20.2.0** (lỗi hỏng dữ liệu khi bật read affinity) | OK; phương án bảo thủ: Squid v19.2.x |
| Ceph-CSI | Rook 1.21 triển khai CSI qua **ceph-csi-operator** (subchart `ceph-csi-operator` 1.1.0 trong `rook-ceph` v1.21.4) + chart **`ceph-csi-drivers`** (1.1.x) | Rook 1.21 không còn tự đặt image CSI mặc định | Kiến trúc khác Rook ≤1.18; cần chốt cặp version operator/drivers ở Phase 5 **[CX]** |
| Kernel | 6.8.0 | RBD module; msgr2 bắt buộc mặc định từ Rook 1.21 → kernel ≥ 5.11; CephFS quota ≥ 4.17; RBD features nâng cao ≥ 5.4 | OK. `modprobe rbd`/`ceph` sẽ kiểm tra trên node mới |
| udev, lvm2 | Chưa kiểm tra trên node mới | udev bắt buộc; lvm2 cần khi mã hoá/metadata device/`osdsPerDevice>1`, khuyến nghị cài | Cài trong Ansible role |
| containerd | 2.2.1, cgroup systemd | Không có ràng buộc version; Rook cảnh báo `LimitNOFILE` quá thấp gây mon mất quorum | Kiểm tra unit containerd trên node mới |
| Cilium | v1.16.0 | Bản stable 1.20.x test K8s 1.33–1.36; 1.16 đã EOL | **Rủi ro nền tảng**, không chặn Rook. Đề xuất track nâng Cilium riêng |
| Argo CD | v3.5.3 | Multi-source, custom Lua health check qua `argocd-cm` | OK |
| Prometheus Operator | v0.88.1 | ServiceMonitor/PrometheusRule `monitoring.coreos.com/v1` | OK |
| Snapshot | Chưa có | Cần external-snapshotter CRD + snapshot-controller tương thích K8s 1.34 | **Prerequisite**, chốt version ở Phase 5 **[CX]** |
| Helm chart tag | `rook-ceph` hiển thị cả `1.21.4` (index) và `v1.21.4` (Chart.yaml); `rook-ceph-cluster` là `v1.21.4` | Từ 1.21, chart OCI bỏ tiền tố `v` | Chốt chính xác `targetRevision` bằng `helm template` trước khi commit |

Không dùng tag `latest` hoặc tag chung như `v20`: pin `quay.io/ceph/ceph:v20.2.4` (hoặc tag build có ngày `v20.2.4-YYYYMMDD`).

---

## 6. Dung lượng Ceph so với nhu cầu

Công thức: khả dụng = raw / 3 (replica 3). Ceph mặc định `nearfull 0.85`, `backfillfull 0.90`, `full 0.95`. Với đúng 3 host và `failureDomain: host`, khi mất 1 host Ceph **không có chỗ để tái tạo bản sao thứ 3** → cluster chạy degraded (vẫn đọc/ghi với `min_size 2`) cho tới khi host trở lại; vì vậy không cần chừa "một host" dung lượng, nhưng cần chừa cho tăng trưởng và recovery.

| Cấu hình | Raw | Khả dụng lý thuyết | Ngưỡng nearfull (85%) | Nên vận hành tối đa (70%) |
|----------|----:|-------------------:|----------------------:|--------------------------:|
| 3 × 200 GB | 600 GB | 200 GB | 170 GB | **~140 GB** |
| 3 × 150 GB | 450 GB | 150 GB | 127 GB | **~105 GB** |

So với nhu cầu:

- Dữ liệu NFS thực tế 255 GiB > 140 GB → **không chuyển toàn bộ**.
- Nhóm ứng viên phù hợp dung lượng (cấp phát ~90 GiB, dữ liệu thật dự kiến nhỏ hơn): PostgreSQL, Vault, Harbor DB/Redis/jobservice, RabbitMQ, Redis, Jenkins, Grafana, Alertmanager.
- Nhóm **ở lại NFS** cho đến khi mở rộng: MinIO (200Gi), Elasticsearch (50Gi), Kafka (60Gi), Harbor registry (30Gi), Prometheus (20Gi), Ollama models (20Gi).
- Workload tương lai (Wazuh Indexer, OpenSearch, MongoDB, Vector DB) cần capacity plan riêng; với 140 GB gần như chắc chắn phải mở rộng (thêm OSD/disk) trước khi đưa lên.

Ghi chú: dữ liệu theo PVC cần `du` trên NFS server để chốt danh sách ở Phase 10.

---

## 7. Đánh giá RAM 8 GB / storage node (sơ bộ, chốt ở Phase 1)

Ước tính cho mỗi storage node ở trạng thái recovery (giá trị limit/target, theo khuyến nghị mẫu của Rook):

| Thành phần | Mỗi node | Ghi chú |
|-----------|---------:|---------|
| OSD (1 × SSD) | 4 GiB | `osd_memory_target` mặc định 4 GiB; < 2 GiB dễ chậm/OOM khi recovery |
| MON | 1–2 GiB | 3 MON, mỗi node một |
| MGR | 0.5–1 GiB | 2 MGR trên 2/3 node |
| MDS (nếu CephFS) | 1–2 GiB | active + standby trên 2/3 node |
| CSI node plugin RBD + CephFS, crash collector, exporter | ~0.5 GiB | |
| Cilium agent + envoy, kube-proxy, node-exporter, fluent-bit, csi-nfs-node | ~0.7–1 GiB | DaemonSet hiện có |
| OS, kubelet, containerd, page cache tối thiểu | ~1–1.5 GiB | Hiện **không** có `systemReserved/kubeReserved` |
| **Tổng** | **~9–12 GiB** | |

→ **8 GB không đủ** (OSD/MON có nguy cơ OOMKilled đúng lúc recovery). Tối thiểu **12 GB**, khuyến nghị **16 GB**, kèm **memory reservation 100%** trên ESXi cho 3 VM này (tránh ballooning/swap của hypervisor làm treo OSD, đồng thời không tạo file `.vswp` chiếm datastore). Host còn 131.88 GB trống nên +48 GB vẫn để lại ~84 GB.

CPU: 4 vCPU/node đủ cho 1 OSD SSD + MON/MGR/MDS ở quy mô lab. Rủi ro là **overcommit CPU** (36 vCPU K8s + 12 mới + các VM khác trên 36 thread) → cần đo `%RDY` bằng `esxtop`.

OS disk 40 GB: chứa `/var/lib/rook` (RocksDB của MON, có thể phình vài–vài chục GB khi cluster unhealthy lâu), image Ceph (~1.5 GB) và image hệ thống. Đề xuất **50–60 GB** nếu datastore cho phép; tối thiểu giữ 40 GB và cảnh báo `mon_data_avail_warn` (30%).

---

## 8. Datastore placement sau khi tạo VM

Giả định mỗi VM: OS disk 40 GB + data disk thick provisioned (Ceph không nên nằm trên thin disk — datastore đầy sẽ làm VM bị pause). Ngưỡng an toàn đề xuất: **≥ 20% trống** mỗi datastore.

| Phương án | datastore1 (617) | datastore3 (745) | datastore4 (953.75) | Đánh giá |
|-----------|-----------------:|-----------------:|--------------------:|----------|
| A. 200 GB data, RAM 8 GB, không reservation (.vswp 8 GB) | 91.4 GB (14.8%) | 228.3 GB (30.6%) | 150.0 GB (15.7%) | ds1, ds4 dưới ngưỡng |
| A'. 200 GB data, reservation 100% (không .vswp) | 99.4 GB (16.1%) | 236.3 GB (31.7%) | 158.0 GB (16.6%) | ds1, ds4 vẫn dưới ngưỡng |
| **B. 150 GB data, reservation 100%** | 149.4 GB (24.2%) | 286.3 GB (38.4%) | 208.0 GB (21.8%) | **Đạt ngưỡng**; Ceph khả dụng ~150 GB |
| C. 200 GB data trên ds3 cho storage02, ds1/ds4 giữ 200 GB nhưng OS disk của storage01/03 đặt ở ds3 | 139.4 GB (22.6%) | 156.3 GB (21.0%) | 198.0 GB (20.8%) | Đạt ngưỡng, giữ 600 GB raw; nhưng ds3 gánh I/O OS của 3 VM |

Khuyến nghị sơ bộ: **B** (an toàn nhất, dễ mở rộng sau bằng cách tăng kích thước VMDK/thêm OSD khi có datastore mới) hoặc **C** (giữ 600 GB raw). Quyết định cuối phụ thuộc kết quả `esxcli` (loại đĩa, ánh xạ vật lý, latency) và provisioned capacity.

---

## 9. Rủi ro

| # | Rủi ro | Mức | Giảm thiểu |
|---|--------|-----|-----------|
| R1 | Một host ESXi, một NIC: lỗi host/NIC/nguồn làm mất toàn bộ cụm K8s lẫn Ceph | Cao | Ghi rõ trong HLD; backup ra ngoài host (NFS server nếu là máy vật lý khác **[CX]**, hoặc S3 ngoài) |
| R2 | Datastore cùng RAID/controller → lỗi đồng thời 3 OSD | Cao | Xác minh `esxcli`; nếu chung, coi Ceph chỉ bảo vệ lỗi VM/OS, backup là bắt buộc |
| R3 | Ceph khả dụng (~105–140 GB) < dữ liệu NFS (255 GiB) | Cao | Migration có chọn lọc; capacity gate trước mỗi đợt |
| R4 | RAM 8 GB → OSD/MON OOM khi recovery | Cao | 12–16 GB + reservation 100% |
| R5 | datastore1/4 còn < 20% trống với phương án 200 GB | Trung bình | Phương án B hoặc C |
| R6 | Auto-sync `platform-app-of-apps-dev-k8s`: file chưa commit trong `applications/platform/` sẽ tự triển khai Rook lên worker ứng dụng nếu bị push | Cao | Gỡ các file đó (mục 11); đặt Rook vào group `storage` riêng, chưa auto-sync |
| R7 | Cilium 1.16.0 EOL, chưa test với K8s 1.34; cilium-agent master restart 91 lần | Trung bình | Track nâng Cilium riêng; điều tra restart trước khi thêm node |
| R8 | Không có `systemReserved/kubeReserved`, eviction memory 100Mi | Trung bình | Cấu hình reservation cho storage node qua kubelet config (chỉ node mới) |
| R9 | Không có backup/snapshot tự động; NFS đã dùng 65% | Cao | Backup NFS trước mọi migration; triển khai snapshot-controller; Velero/backup ứng dụng ở Phase 10/backup guide |
| R10 | Ceph traffic đi qua VXLAN của Cilium (CPU overhead, MTU) | Trung bình | Phase 1 so sánh pod network vs `network.provider: host` |
| R11 | Overcommit CPU trên host | Trung bình | Đo `%RDY`; cân nhắc CPU reservation nhỏ cho storage VM |
| R12 | Instana agent không chạy trên storage node có taint | Thấp | Thêm toleration nếu cần giám sát Instana |
| R13 | kubectl client 1.32 lệch 2 minor với server | Thấp | Nâng kubectl 1.34 trên máy vận hành |
| R14 | Workload tương lai (Wazuh/OpenSearch/Vector DB) vượt dung lượng | Cao | Capacity plan riêng trước khi onboard |

---

## 10. Prerequisites trước Phase 1–5

1. Kết quả `esxcli`/`esxtop` mục 4 (loại đĩa, ánh xạ vật lý, latency, NIC speed, tổng vCPU, provisioned capacity).
2. `du -sh /shares/registry/*/*` trên NFS server (read-only) và xác nhận NFS server là VM trên cùng ESXi hay máy vật lý riêng.
3. Thông tin mạng cho 3 VM: hostname, IP tĩnh, gateway, DNS, NTP, port group; có vCenter hay chỉ ESXi; tên golden template (nếu có).
4. Chốt RAM (12/16 GB), data disk (phương án B/C), OS disk (40/50/60 GB).
5. Control node chạy Ansible (Linux/WSL) có SSH tới 3 VM và tới `npd-master` (để tạo join command, không lưu token).
6. Gỡ các file Rook chưa commit (mục 11).
7. Đồng ý đặt Rook vào group GitOps mới `storage` với auto-sync **tắt** ở giai đoạn đầu.

---

## 11. Artefact chưa commit từ lần làm việc trước

`git status` của `cloud-native-platform` cho thấy các thay đổi chưa commit, tạo ở phiên trước với giả định khác (OSD trên worker ứng dụng):

| File | Xung đột với yêu cầu hiện tại |
|------|-------------------------------|
| `environments/dev-k8s/argocd/applications/platform/rook-ceph-operator.yaml` | Rook v1.18 (hết bảo trì), values CSI kiểu cũ (Rook 1.21 dùng ceph-csi-operator); nằm trong thư mục đang auto-sync |
| `environments/dev-k8s/argocd/applications/platform/rook-ceph-cluster.yaml` | `useAllNodes: true` + `deviceFilter: ^sdb$` (cấm giả định `/dev/sdb`), OSD trên `npd-worker01/03/04/05`, đặt `ceph-block` làm ứng viên default |
| `environments/dev-k8s/scripts/rook-ceph-node-prep.sh` | Có chế độ `--wipe` (sgdisk/dd) — trái quy tắc không tự động xoá đĩa |
| `environments/dev-k8s/scripts/migrate-pvc-nfs-to-ceph.sh` | Có `--precopy` rsync khi ứng dụng đang chạy (trái quy tắc với MinIO/DB) |
| `environments/dev-k8s/ROOK-CEPH-MIGRATION-PLAN.md` | Kế hoạch đổi default StorageClass, chuyển toàn bộ 470 GiB |
| `environments/dev-k8s/manifests/test/test-pvc-ceph.yaml` | Dùng tên SC `ceph-block` (thiết kế mới là `ceph-rbd`) |
| `environments/dev-k8s/appproject.yaml`, `README.md` (modified) | Thêm repo Rook v1.18 và mô tả các file trên |

Đề xuất: **khôi phục/xoá toàn bộ các thay đổi này** (`git checkout -- appproject.yaml README.md` và xoá 6 file mới) trước khi bắt đầu Phase 1; nội dung hữu ích sẽ được viết lại đúng yêu cầu ở các phase sau. Chỉ thực hiện khi được phê duyệt.

**Đã thực hiện (2026-12-19, sau phê duyệt)**: đã revert 2 file và xoá 6 file; `git status` chỉ còn `docs/rook-ceph/`.

---

## 12. Kế hoạch triển khai đề xuất

Vị trí file theo convention repo (cần xác nhận):

```text
cloud-native-platform/
├── docs/rook-ceph/                                   # 00–13 + diagrams/ (tiếng Việt)
├── infrastructure/ansible/storage-nodes/             # mới: inventory, roles, playbooks (Phase 3–4)
└── phase9-gitops-platform/environments/dev-k8s/
    ├── argocd/applications/storage-app-of-apps.yaml  # group mới, KHÔNG automated ban đầu
    ├── argocd/applications/storage/                  # Application cho từng lớp (wave)
    ├── manifests/rook-ceph/{pools,filesystems,storageclasses,snapshots,monitoring,tests}/
    ├── values/rook-ceph/values-{operator,cluster,csi-drivers}.yaml
    └── scripts/rook-ceph/{preflight,validate-disks,validate-cluster,storage-benchmark,capacity-report}.sh
```

Lưu ý: root `argocd/app-of-apps.yaml` include `*-app-of-apps.yaml` — hiện **chưa** được apply, nhưng nếu sau này apply thì `storage-app-of-apps.yaml` sẽ tự được nhận. Thiết kế Phase 9 sẽ tính tới điểm này.

| Phase | Nội dung chính | Deliverable | Gate phê duyệt |
|-------|----------------|-------------|----------------|
| 1 Architecture | HLD/LLD, Mermaid + draw.io (before/after), sizing, placement, network (pod vs host network), failure domain, security (namespace PSA privileged, NetworkPolicy), monitoring, backup | `01`–`03` docs, `diagrams/` | Chốt RAM, disk, version, network |
| 2 VM provisioning | (Loại khỏi phạm vi theo yêu cầu) — chỉ hướng dẫn tạo VM thủ công: 2 VMDK, thick provision, reservation, `disk.EnableUUID=TRUE` để có `/dev/disk/by-id` ổn định | `04-vmware-provisioning.md` | Người vận hành tạo VM |
| 3 Bootstrap | Ansible idempotent, check mode, inventory riêng chỉ chứa 3 storage node: hostname, DNS/NTP, swap off, modules/sysctl, containerd 2.2.x (systemd cgroup), kubeadm/kubelet/kubectl **1.34.12** (pin + hold), lvm2/udev, disk validation read-only (`lsblk/blkid/findmnt/pvs/vgs/lvs/wipefs -n`), join bằng token tạo tại chỗ (`no_log`), kiểm tra Cilium | `infrastructure/ansible/storage-nodes/`, `05-worker-bootstrap.md` | Disk validation pass trên cả 3 node |
| 4 Scheduling | Label `node-role.kubernetes.io/storage=true`, `storage=ceph`, `workload=storage`; taint `dedicated=storage:NoSchedule`; kubelet `systemReserved/kubeReserved` cho node mới; xác minh toleration DaemonSet | Ansible task + doc | Kiểm tra không có pod ứng dụng nào bị dời |
| 5 Rook-Ceph | Rook v1.21.4 + ceph-csi-operator/drivers + CephCluster Ceph v20.2.4, explicit `nodes[].devices[]` theo `/dev/disk/by-id/...` đã xác minh, `useAllNodes/useAllDevices: false`, mon 3/mgr 2/mds 1+1, dashboard nội bộ, toolbox; snapshot-controller | `values/rook-ceph/`, `manifests/rook-ceph/`, `06-*.md` | `helm template` + dry-run; phê duyệt `kubectl apply`/sync |
| 6 StorageClasses | `ceph-rbd` (Retain), `ceph-filesystem` (Retain), `ceph-rbd-test` (Delete); VolumeSnapshotClass RBD + CephFS; **không** đổi default, **không** xoá `nfs-csi` | `07-storageclasses.md` | |
| 7 Validation | Script kiểm tra health/quorum/PG, PVC RWO/RWX, expansion, snapshot/restore, reschedule, fio giới hạn (`--rate_iops`, runtime ngắn) trên PVC test; failure test từng bước sau xác nhận | `scripts/rook-ceph/*`, `manifests/rook-ceph/tests/`, `08-validation.md` | HEALTH_OK; người vận hành duyệt từng failure test |
| 8 Monitoring | ServiceMonitor + PrometheusRule (dùng Prometheus hiện có), alert 70/80/85% đối chiếu nearfull/backfillfull/full thực tế, dashboard Grafana qua ConfigMap sidecar | `09-monitoring.md`, `10-troubleshooting.md` | |
| 9 GitOps | Group `storage`, sync wave + custom Lua health check cho `CephCluster`/`CephBlockPool`/`CephFilesystem`, `prune: false`, không `cleanupPolicy`, annotation chống xoá (`argocd.argoproj.io/sync-options: Delete=false`), Prune/Delete chỉ thủ công | Applications + AppProject | Phê duyệt bật auto-sync |
| 10 Migration plan | Inventory chi tiết (cần `du`), chiến lược theo loại workload (DB native dump/replication, MinIO `mc mirror`, OpenSearch snapshot, Jenkins quiesce + rsync + checksum), capacity gate, rollback, acceptance | `11`–`13` docs | Không thực thi migration |

---

## 13. Cần xác nhận trước khi sang Phase 1

1. Cả 4 datastore là SSD? Kết quả `esxcli` về ánh xạ vật lý/RAID và latency.
2. RAM storage node: 12 GB hay 16 GB (khuyến nghị 16 GB + reservation 100%).
3. Data disk/placement: phương án B (3 × 150 GB) hay C (3 × 200 GB, dời OS disk storage01/03 sang datastore3), OS disk 40/50/60 GB.
4. Phiên bản: Rook v1.21.4 + Ceph v20.2.4 Tentacle (khuyến nghị) hay Ceph v19.2.x Squid.
5. Hostname: giữ `npd-storage01..03` hay theo convention hiện tại `npd-storage01..03`; IP tĩnh, gateway, DNS, NTP, port group; vCenter hay ESXi đơn; golden template.
6. NFS server 10.100.1.180 là VM trên cùng ESXi hay máy riêng (quyết định nơi chứa backup).
7. Đồng ý gỡ các file Rook chưa commit (mục 11).
8. Vị trí Ansible: `cloud-native-platform/infrastructure/ansible/storage-nodes/`.
9. Có cần Instana agent trên storage node không.
10. Cilium 1.16.0: chấp nhận rủi ro và nâng cấp ở track riêng, hay nâng trước khi thêm storage node.

---

## 14. Nhật ký quyết định

| Ngày | Quyết định | Hệ quả |
|------|-----------|--------|
| 2026-12-19 | Gỡ các file Rook chưa commit (mục 11) | Đã thực hiện |
| 2026-12-19 | RAM storage VM **giữ 8 GB**, người vận hành chấp nhận rủi ro | Phase 1 thiết kế resource chặt, MDS standby nguội, tiêu chí bắt buộc nâng RAM (xem `03-resource-sizing.md`) |
| 2026-12-19 | Phương án **B**: data disk 3 × 150 GB, mỗi VM nằm trọn trên datastore1/3/4 | Raw 450 GB, khả dụng ~150 GB, vận hành tối đa ~105 GB |
| 2026-12-19 | Rook v1.21.4 + **Ceph v20.2.4 Tentacle** | Pin image, không dùng tag chung |
| 2026-12-19 | Phê duyệt bắt đầu Phase 1 (chỉ tài liệu) | |
| 2026-12-19 | Phê duyệt Phase 1; Phase 2 (Terraform) không dùng | Chuyển sang Phase 3 |
| 2026-12-19 | Tên node **`npd-storage01..03`** | Đã cập nhật HLD, LLD, sơ đồ |
| 2026-12-19 | Ansible tại `cloud-native-platform/infrastructure/ansible/storage-nodes/` | Xem `05-worker-bootstrap.md` |
| 2026-12-19 | Mạng Ceph: **host network** | Không đổi được sau khi tạo cụm; firewall host làm ở Phase 5 |
| 2026-12-19 | **Hoãn CephFS** (chỉ RBD giai đoạn đầu) | Không chạy MDS → tiết kiệm ~0.5–1 GiB RAM trên 2 node |
| 2026-12-19 | Duyệt code Ansible Phase 3; chờ VM và thông tin IP/DNS/NTP để chạy discover + preflight | Chưa chạy lên máy nào |
| 2026-12-19 | VM `npd-storage01..03` = 10.100.1.131–133; máy Ansible = F5-LB 10.100.1.100 | `discover-reference.yml` chạy OK |
| 2026-12-19 | **[XM]** containerd trên node hiện có = gói Ubuntu `containerd 2.2.1-0ubuntu1~24.04.3` (không hold), K8s `1.34.12-1.1` (hold), `LimitNOFILE=524288`; tên node phân giải qua `/etc/hosts` | Đã điền `group_vars/all.yml`; storage node sẽ hold cả containerd |
| 2026-12-19 | **[XM]** `preflight.yml` pass trên 3 storage VM: Ubuntu 24.04 / kernel 6.8.0-146, module rbd/ceph có, API server reach được, NTP synced, `sdb` 150 GiB sạch (không partition/fs/signature/LVM) | — |
| 2026-12-19 | **[XM]** Không có `/dev/disk/by-id` (thiếu `disk.EnableUUID=TRUE`, serial rỗng); `sdb` nằm trên **SCSI 0:1** cùng controller với OS disk; `npd-storage02` còn gắn ISO (sr0 3.8G); root `/` xfs 20.9G, còn ~15G chưa phân vùng trên `sda` | **Chặn bootstrap** cho tới khi bật `disk.EnableUUID`; script bỏ fallback `by-path` |
| 2026-12-19 | **[XM]** Sau khi bật `disk.EnableUUID`: OSD disk `npd-storage01` = `wwn-0x6000c298e4bd9bf121cea19e811a10df`, `npd-storage02` = `wwn-0x6000c29a4fca010bcc1d5d846b91fcd9`; `npd-storage03` = `wwn-0x6000c29ba4d58a9ab77af8451094de65`. Root `/` đã nới lên 35.9G trên cả 3. Giữ `sdb` trên SCSI 0:1 (controller 0 đã là PVSCSI) | Ghi vào `hosts.yml`; **preflight pass cả 3 node** |
| 2026-12-19 | Dry-run `bootstrap-storage.yml` trên `npd-storage01` đạt (`failed=0`, 6 lỗi bỏ qua chỉ do check mode); đổi NTP sang giữ `systemd-timesyncd`, giữ FQDN `npd.local` trong `/etc/hosts` | **Duyệt chạy thật bootstrap trên cả 3 node** (tuần tự, chưa join) |
| 2026-12-19 | **[XM]** `bootstrap-storage.yml` hoàn tất trên 3 node (sửa thêm: tạo `/etc/containerd` trước khi copy config). Kiểm tra: swap off, 4 module, containerd 2.2.1 `SystemdCgroup=true`, runc `1.3.4-0ubuntu1~24.04.1` (= worker01), kubeadm v1.34.12, 4 gói hold, `sdb` không filesystem | Sẵn sàng join, chờ phê duyệt |
| 2026-12-19 | **[XM]** `npd-storage01` join thành công: Ready, label `storage=ceph`, `workload=storage`, role `storage`, taint `dedicated=storage:NoSchedule`, chỉ 6 pod DaemonSet. Allocatable **3600m CPU / 15647400Ki (~14.9 GiB) RAM** → VM thực tế có **~16 GB RAM**, không phải 8 GB | Sửa assertion `ready` trong `validate-storage.yml`; cần xác nhận RAM và cập nhật `03-resource-sizing.md` |
| 2026-12-19 | **[XM] Phase 3 hoàn tất**: `npd-storage01..03` Ready, kubelet v1.34.12, label/role/taint đúng, mỗi node 6 pod DaemonSet Running và 0 pod ứng dụng; DaemonSet cilium/cilium-envoy/kube-proxy/csi-nfs-node/node-exporter/fluent-bit = 10/10; instana-agent giữ 4 (không tolerate); không còn bootstrap token; node hiện có không đổi. Cả 3 node allocatable ~14.9 GiB RAM | Chờ phê duyệt Phase 4 |
| 2026-12-19 | **[XM]** 3 storage VM: **16 GB RAM, Reserve all guest memory (All locked)**, Limit Unlimited, Shares Normal; một VM bật Memory Hot Plug | Không balloon/swap; RAM thực tế 16 GB thay cho giả định 8 GB → cập nhật `03-resource-sizing.md` ở Phase 4 |
| 2026-12-19 | Người vận hành xác nhận: Hard disk 2 (Ceph) của 3 VM đã ở **Independent – Persistent** | Snapshot VM không chụp disk Ceph |
| 2026-12-19 | Người vận hành xác nhận: mỗi storage VM nằm trên **một datastore khác nhau** (ảnh chụp cho thấy `npd-storage01` ở datastore3, không phải datastore1 như bản thiết kế; chỉ cần 3 datastore khác nhau, thứ tự không quan trọng) | Không còn rủi ro dồn 2 bản sao lên 1 datastore; cần ghi lại mapping VM → datastore thực tế trước Phase 5 |
| 2026-12-19 | **[XM]** `machine-id`/`product_uuid` của 5 máy đã kiểm đều khác nhau; **SSH host key ED25519 giống nhau trên mọi máy** (clone template) | Rủi ro bảo mật (không phân biệt được máy thật khi SSH) trên node hiện có — ghi nhận, không sửa trong dự án này |
| 2026-12-19 | **[XM] Phase 4**: Rook v1.21.4 cần **3 chart** (`rook-ceph`, `ceph-csi-operator/ceph-csi-drivers` 1.1.1, `rook-ceph-cluster`); toleration CSI nằm trong CR `OperatorConfig`/`Driver`, không còn trong `rook-ceph-operator-config`. `Driver.tolerations: []` ghi đè mặc định (mã nguồn `mergeDriverSpecs`) | Khai báo toleration CSI ở `drivers.rbd.nodePlugin`; LLD 7.1/10 cập nhật; chi tiết `04-node-scheduling.md` |
| 2026-12-19 | Phase 4: CSI node plugin RBD chỉ chạy worker01–05 (toleration cụ thể `workload=ai`, nodeAffinity `storage NotIn [ceph]`), không dùng `Exists` | Đổi so với LLD bản đầu; checklist onboard node có taint mới |
| 2026-12-19 | **[XM]** Cụm **chưa có** CRD `snapshot.storage.k8s.io` và snapshot-controller | Phase 6 cài external-snapshotter trước VolumeSnapshotClass |
| 2026-12-19 | Sizing tính lại cho 16 GB: OSD 4/6 GiB, MON 1/2 GiB, MGR 0.5/1.5 GiB, logCollector tắt; request node nặng nhất (gồm Instana) ~6.6 GiB / 2.49 vCPU; tổng limit ~12.0 < 14.9 GiB | `03-resource-sizing.md` thay bản 8 GB |
| 2026-12-19 | **Phase 4 phê duyệt.** Instana agent **chạy trên storage node** (phương án B, overlay `agent.pod.tolerations`, chưa áp) | `04-node-scheduling.md` mục 7 |
| 2026-12-19 | **[XM]** Instana: `helm upgrade` revision 6 (toleration `dedicated=storage`), DaemonSet 7/7, 1 agent/storage node; rollback = revision 5 | Bước 6 runbook Phase 5 hoàn tất (làm trước Ceph) |
| 2026-12-19 | **[XM]** Gate Phase 5: G2 `validate-storage.yml` pass (đĩa OSD vẫn sạch); G3 `audit-firewall --tags pre`: ufw inactive, iptables INPUT/FORWARD ACCEPT, 0 listener port Ceph trên 3 node; G4 chỉ pod DaemonSet; G5 3 storage node Ready sau reboot (tắt Memory Hot Plug), không cordon; G6 file Phase 5 có trên `origin/main` | Sẵn sàng bước 0 |
| 2026-12-19 | **[XM] Phase 5 bước 0–1**: AppProject `storage` tạo; `storage-rook-ceph-operator` Synced/Healthy; ns `rook-ceph` PSA privileged; 27 CRD; `rook-ceph-operator` (rook/ceph:v1.21.4) + `ceph-csi-controller-manager` (ceph-csi-operator:v1.1.0) Running trên npd-worker04; StorageClass vẫn chỉ `nfs-csi` | Sang bước 2 (CSI drivers) |
| 2026-12-19 | **[XM] Phase 5 bước 2**: `storage-ceph-csi-drivers` Synced/Healthy; Driver RBD có toleration `workload=ai`, affinity `storage NotIn [ceph]`, `snapshotPolicy: volumeSnapshot`; nodeplugin 5/5 trên worker01–05; CSIDriver `rook-ceph.rbd.csi.ceph.com`; image cephcsi v3.18.1, provisioner v6.3.0, resizer v2.2.1, attacher v4.13.0, snapshotter v8.6.0, registrar v2.18.0. Ctrlplugin chỉ 1 replica: chart mặc định `drivers.rbd.controllerPlugin.replicas: 1` ghi đè OperatorConfig | Thêm `drivers.rbd.controllerPlugin.replicas: 2` vào values, sync lại |
| 2026-12-19 | **[XM]** Sau sync lại: ctrlplugin 2/2 trên npd-worker02 + npd-worker03; `storage-ceph-csi-drivers` Synced/Healthy | Bước 2 hoàn tất, sẵn sàng bước 3 |
| 2026-12-19 | **[XM] Phase 5 bước 3**: CephCluster `Ready`; 3 MON quorum (msgr2 only, port 3300), MGR active/standby, 3 OSD up/in (mỗi host 1 OSD, 150 GiB, class ssd), `osd_memory_target` 4 GiB, 0 restart; mọi daemon Ceph trên storage node; SC không đổi. `HEALTH_WARN` do `AUTH_INSECURE_*`: khoá CSI kiểu `aes` vì khoá `aes256k` cần kernel 7.0+ (node đang 6.x). Daemon core không bị `AUTH_INSECURE_SERVICE_KEY_TYPE` | Ghim `security.cephx.csi.keyType: aes`, mute 4 cảnh báo `AUTH_INSECURE_*` qua `healthCheck.muteHealthWarning`; unmute khi mọi node lên kernel 7.0+ và đã rotate khoá CSI |
| 2026-12-19 | **[XM]** Sau sync lại: `HEALTH_OK` (4 cảnh báo muted, sticky); CSI keyType `aes`, khoá CSI vẫn generation `.1` (không bị rotate); kernel worker `6.8.0-146-generic` | Bước 3 hoàn tất, sẵn sàng bước 4 |
| 2026-12-19 | **[XM] Phase 5 bước 4**: `storage-rook-ceph-pools` Synced/Healthy; `ceph-rbd-pool` Ready, size 3/min 2, failure domain host, `application rbd`, target ratio 0.75; autoscaler sẽ tăng PG 1 → 128; `HEALTH_OK`, 2 PG active+clean; SC không đổi; ServiceMonitor `rook-ceph-mgr`, `rook-ceph-exporter` đã tạo | Bước 4 hoàn tất; còn kiểm tra Prometheus scrape + dashboard |
| 2026-12-19 | **[XM]** Prometheus (`serviceMonitorSelector: {}`, nhận mọi namespace) scrape `rook-ceph-mgr` (:9283, mgr active) và 3 `rook-ceph-exporter` (:9926) đều `up`; `ceph_health_status` = 0 | Tiêu chí 7 Phase 5 đạt; không cần đổi label ServiceMonitor |
| 2026-12-19 | **[XM]** Dashboard qua port-forward: 3 host, 3 MON, 2 MGR, 3 OSD; biểu đồ lỗi vì chưa cấu hình Prometheus API. Người dùng yêu cầu dùng HAProxy Ingress như các UI nội bộ khác | Thêm `dashboard.prometheusEndpoint` (svc Prometheus nội bộ) và Ingress `npd-ceph.co` (`ingressClassName: haproxy`, TLS kết thúc ở F5, `server-ssl` tới mgr). Điều kiện: VIP chỉ nội bộ, không Internet; đổi mật khẩu admin |
| 2026-12-19 | **[XM]** `https://npd-ceph.co` qua f5-lb (`46-npd-ceph.conf`) → HAProxy → mgr: đăng nhập OK, 3 host / 3 MON / 2 MGR / 3 OSD / 2 pool, biểu đồ Prometheus có số liệu. Telemetry hiển thị **Active**; trình duyệt báo "Not secure" (cert chưa có SAN `npd-ceph.co`) | **Phase 5 hoàn tất.** Cần xác nhận telemetry là chủ ý (gửi dữ liệu ẩn danh ra Internet) — nếu không: `ceph telemetry off` |
| 2026-12-19 | Phase 6 chuẩn bị: external-snapshotter **v8.6.0** (khớp sidecar; ghim image vì manifest upstream ghi v8.5.0) qua kustomize remote base, ns riêng `snapshot-controller` (người dùng chọn thay vì `kube-system`); StorageClass `ceph-rbd` (Retain) / `ceph-rbd-test` (Delete) theo ví dụ Rook v1.21.4, `imageFeatures` đầy đủ (kernel 6.8); VolumeSnapshotClass Retain/Delete; AppProject + đích `snapshot-controller`, whitelist StorageClass/VolumeSnapshotClass. Render + dry-run OK | `07-storageclass-snapshot.md`; **đã phê duyệt**, smoke test trong Phase 6 |
| 2026-12-19 | **[XM] Phase 6 bước 1–3**: AppProject cập nhật; `storage-snapshot-controller` Synced/Healthy (6 CRD, controller v8.6.0 2/2 trên worker01/03, leader lease trong ns `snapshot-controller`, CRB subject đúng ns); `storage-rook-ceph-storageclasses` Synced/Healthy: `ceph-rbd` Retain, `ceph-rbd-test` Delete, VSC Retain/Delete; `nfs-csi` vẫn là default duy nhất | — |
| 2026-12-19 | **[XM] Phase 6 bước 4 (smoke test, ns `ceph-smoke`)**: PVC 1Gi `ceph-rbd-test` Bound, mount `/dev/rbd0` ext4 trên worker01; VolumeSnapshot `readyToUse` sau ~1s; PVC restore Bound, đọc lại đúng `hello-ceph`; `rbd ls` thấy `csi-vol` (excl lock), `csi-snap` (clone từ snapshot), `csi-vol` restore (clone từ `csi-snap`); `HEALTH_OK` | Đã dọn: `ceph-smoke` NotFound, 0 PV Ceph, `rbd ls`/`rbd trash ls` rỗng. **Phase 6 hoàn tất** |
| 2026-12-19 | Phase 7 chuẩn bị: `08-validation.md` + `validation/fio-job.yaml`. Nhóm A chức năng (Retain, expand online, move pod, RWO Multi-Attach, snapshot Retain, raw block), nhóm B fio baseline trên PVC `ceph-rbd-test` 10Gi (7 bài, ~8 phút), nhóm C chịu lỗi (MGR, MON, OSD, CSI nodeplugin, 1 storage node) — mỗi bài xác nhận riêng | **Phê duyệt A + B**; C (gồm C5, cuối cùng, ngoài giờ cao điểm) xác nhận từng bài |
| 2026-12-19 | **[XM] Phase 7 A1–A2**: A1 Retain đạt (PV Released, image còn; dọn bằng patch `Delete`, không `rbd rm`); A2 expand online 2Gi → 4Gi đạt, pod không restart, ext4 resize sau ~82 s (chu kỳ kubelet) | Kết quả ghi trong `08-validation.md` mục 8 |
| 2026-12-19 | **[XM] Phase 7 A3–A4**: A3 chuyển pod worker02 → worker03, dữ liệu còn, reattach 10 s; A4 pod thứ hai trên worker04 bị chặn `Multi-Attach error` (RWO) | — |
| 2026-12-19 | **[XM] Phase 7 A5–A6**: snapshot Retain giữ content + `csi-snap` sau khi xoá VolumeSnapshot, dọn qua CSI sạch; raw block `volumeMode: Block` OK. **Nhóm A đạt 6/6** | Sang nhóm B (fio) |
| 2026-12-19 | **[XM] Phase 7 nhóm B (fio lần 1)**: randwrite 4k qd32 3,473 IOPS (p99 25 ms); seqwrite 266 MiB/s; seqread 503 MiB/s; randwrite 4k qd1 2.1 ms avg / 5.8 ms p99; fdatasync 4k 133 IOPS, p99 19.3 ms; không lỗi I/O, `HEALTH_OK`. randread 47.7k IOPS **không hợp lệ** (file chưa ghi kín, ext4 unwritten extents) | Thêm bước prefill vào `fio-job.yaml`; chạy lại để lấy số đọc ngẫu nhiên đúng |
| 2026-12-19 | **[XM] Phase 7 nhóm B (fio lần 2, có prefill — số chính thức)**: randread 4k qd32 14.2k IOPS (p99 6.5 ms); randrw 70/30 3,817 r / 1,639 w IOPS; randwrite 4k qd32 3,506 IOPS; seqwrite 270 MiB/s; seqread 642 MiB/s; qd1 write 2.15 ms (p99 5.9 ms); fdatasync 141 IOPS (p99 18.2 ms). Không lỗi I/O | **Nhóm B hoàn tất.** Phù hợp: Vault, Keycloak, Grafana, Jenkins, Redis, PostgreSQL tải vừa; DB ghi nặng cần theo dõi fsync p99 |
| 2026-12-19 | **[XM]** Sau fio: `HEALTH_WARN MON_CLOCK_SKEW` — mon.b 56 ms, mon.c 72 ms (ngưỡng 50 ms). Storage node dùng `systemd-timesyncd` → `ntp.ubuntu.com` qua Internet, poll 34 phút, offset +4.7 / +46.6 / +13.6 ms, jitter 10–24 ms, mỗi node một server khác nhau; mon.a (leader, storage02) lệch nhiều nhất. Quorum vẫn 3/3, I/O bình thường | Nhóm C tạm dừng. Chuẩn bị `playbooks/time-sync.yml` (chrony, `serial: 1`, kiểm tra quorum trước/sau từng node, `chronyc waitsync`); `validate-storage.yml` kiểm tra chrony + offset < 10 ms. Chờ phê duyệt |
| 2026-12-19 | Chạy `time-sync.yml` trên 3 storage node: chrony active, offset < 10 ms. `ceph time-sync-status`: skew a 0, b 0, c 0.46 ms (trước đó 56/72 ms) → `HEALTH_OK`. `validate-storage.yml` fail ở check "disk untouched" vì `sdb` đã là OSD (đúng kỳ vọng sau Phase 5) → thêm `ceph_osd_provisioned: true`: kiểm tra `sdb` mang BlueStore, cho phép pod namespace `rook-ceph` trên storage node | Nhóm C mở lại; chạy từng test, bắt đầu C1 |
| 2026-12-19 | **[XM]** Phase 7 nhóm C 5/5 đạt: C1 MGR failover (`ceph mgr fail` < 6 s), C2 MON loss (election ~2 s), C3 OSD loss (degraded 75 s, osd boot 68 s), C4 CSI nodeplugin restart (không ảnh hưởng krbd), C5 tắt storage03 (~8 phút 2/3, I/O stall **11 s** lúc mon election, `HEALTH_OK` 12 s sau `osd.2 boot`). Không mất dữ liệu, không rebalance | Ghi nhận: ứng dụng phải chịu được I/O stall ~10–15 s khi mất 1 storage node; bảo trì node storage giữ < 5 phút hoặc `noout` + theo dõi `monOutTimeout` 10 phút |
| 2026-12-19 | Chấp nhận C5 kèm ghi chú (tiêu chí 3 Phase 7: mất 1 storage node → I/O treo ~10–15 s). Dọn `ceph-test`: 4 PVC đều `ceph-rbd-test` (Delete), xoá namespace → 0 PV `ceph-rbd*`, 0 VolumeSnapshotContent, `rbd ls` / `rbd trash ls` rỗng, không còn `noout`, `HEALTH_OK` 129 PG `active+clean`; `nfs-csi` vẫn là default duy nhất. mgr-a sau C5 chạy trên storage01 | **Phase 7 hoàn tất** (A 6/6, B 7/7, C 5/5). Chờ duyệt Phase 8 |
| 2026-12-19 | Tiêu chí 5 Phase 7: mọi Application `Healthy`, mọi PVC `Bound`. 4 app `OutOfSync` **không liên quan Ceph**: `banking-transfer-service` (Deployment `transfer-service`, sync lần cuối 2026-11-15), `observability-monitoring-config` (PodMonitor `kafka-resources`, ScrapeConfig `nfs-server` — diff sau sync, nghi field mặc định do CRD điền), `platform-ingress` (Ingress `coroot`, sync lần cuối 2026-10-04), `platform-vault` (`vault-agent-injector-cfg` — `caBundle` do injector tự ghi). Không resource nào thuộc `rook-ceph`/`snapshot-controller`; không app nào đọc `gitops-env.yaml` | Tiêu chí 5 đạt. Drift cũ để xử lý riêng (ignoreDifferences), ngoài phạm vi dự án Ceph |
| 2026-12-19 | **Duyệt Phase 8.** Chuẩn bị (chưa apply): bật rule chuẩn Rook (89 → 83: `CephOSDDownHigh` thêm `for: 3m` vì 1/3 OSD = 33% sẽ báo critical ngay khi restart; tắt 6 rule nhóm `nodes` áp cho mọi node, trùng kube-prometheus-stack). Thêm `npd-ceph-alerts` (11 alert) + 5 dashboard ceph-mixin v20.2.4 qua Application mới `storage-rook-ceph-monitoring` (wave 15, project `storage`, sync tay, ServerSideApply). Không đụng Alertmanager/kube-prometheus-stack/`observability-monitoring-config` (app này auto-sync + đang drift) | Runbook `09-monitoring.md`; chờ output bước 0 |
| 2026-12-19 | Phase 8 triển khai: `node_timex_offset_seconds` luôn 0 với chrony → đổi alert thành `CephHostClockUnsynchronised` (`node_timex_sync_status`). Sync `storage-rook-ceph-cluster` (diff chỉ PrometheusRule) + app mới `storage-rook-ceph-monitoring`. Prometheus nạp 83 + 11 alert, 0 rule lỗi, 0 alert Ceph firing khi `HEALTH_OK`. 5 dashboard có dữ liệu (hàng "Physical Device" trống — giới hạn join instance/hostname). Test đường báo: PVC selector `Pending` (`claim Selector is not supported`) lúc 23:44 | **Phase 8 đóng theo quyết định người dùng**; tiêu chí 4 (tin FIRING/RESOLVED Telegram) **chưa xác nhận** — kiểm khi `CephPVCPending` bắn (~23:50), sau đó xoá ns `ceph-alert-test` |
| 2026-12-19 | Người dùng **bỏ** việc gom Ceph vào app-of-apps (đã soạn rồi huỷ, chưa push). **Phase 9 đổi thành: migrate dữ liệu mọi ứng dụng từ NFS sang Ceph** (trước là một phần Phase 10) | Bắt đầu bằng kiểm kê PVC NFS (read-only) |
| 2026-12-19 | **[XM] Kiểm kê Phase 9** (`du` trên NFS server, `df`: 265G/391G, 71%). 21 PVC vẫn đúng mục 3.5. Dữ liệu thật của PVC đang dùng ~223 GiB: Elasticsearch **131G** (PVC 50Gi), MinIO 53G, harbor-registry 21G, Prometheus 7.1G, PostgreSQL 2 × 3.8G (PVC 1Gi), Ollama 1.8G, Jenkins 0.7G, còn lại < 0.3G. NFS không áp quota nên ES và PostgreSQL vượt dung lượng PVC → PVC Ceph phải tạo lớn hơn. Thư mục mồ côi không thuộc PVC nào: `observability_old_20261003` ~29G, `logging/npd-logs-master-0` 7.9G (không migrate, không xoá). Mọi Application quản lý workload có PVC đều auto-sync + selfHeal (trừ `infra-kafka` selfHeal=false), và Application con bị app-of-apps cha selfHeal | Ngưỡng vận hành Ceph ~105 GB → không chuyển được toàn bộ; chờ người dùng chọn phạm vi |
| 2026-12-19 | Người dùng chọn: dọn Elasticsearch trước rồi tính lại; thứ tự migrate rủi ro thấp trước (Grafana/Alertmanager/Jenkins/Ollama → Harbor → Prometheus → Redis/RabbitMQ/Kafka → PostgreSQL/Vault). **[XM] Kiểm kê ES**: green, 185 shard, 130.2 GB; `traces-apm-default` chiếm **122 GB** (3 backing index: 12-07 50 GB, 12-12 50 GB, 12-17 21.9 GB đang ghi) — khoảng 10 GB/ngày, ~29 triệu span/ngày, vì OTel Collector gửi 100% trace (không sampling). Chính sách mặc định `traces-apm.traces-default_policy` (rollover 50 GB/30 ngày, xoá 10 ngày sau rollover) → tự xoá index 12-07 khoảng 12-22, 12-12 khoảng 12-27. Log `logs-*` (7 ngày) chỉ ~4.3 GB. `es-setup` ghi đè mọi component template APM `@custom` mỗi ngày 03:00 → mọi chỉnh retention APM phải sửa trong script (Git) | Chờ người dùng chọn retention trace và sampling |
| 2026-12-19 | Người dùng chọn: giữ trace APM **2 ngày**, gửi **10%** trace sang APM, **chờ** index cũ tự hết hạn (không xoá tay). Sửa `es-setup.yaml` (ILM `traces-apm-retention-2d` rollover 1d/10gb, xoá sau 2d; gắn vào `traces-apm@custom`; rollover một lần) và `values-otel-collector.yaml` (pipeline `traces/apm` có `probabilistic_sampler` 10%, pipeline `traces` giữ 100% cho Instana + spanmetrics). MinIO ở lại NFS | Runbook `11-migration.md` mục 4; chờ push (2 app auto-sync) |
| 2026-12-19 | Người dùng xác nhận **mục tiêu cuối là bỏ hẳn NFS**, không có đĩa OSD mới. MinIO (bucket `movies posters raw backups`, 53 GB) thành đợt cuối, chỉ chuyển khi dọn bớt dữ liệu (tổng ≤ ~95 GB) hoặc nới VMDK OSD cả 3 node. Đổi default StorageClass, thư mục mồ côi, nơi đặt backup ngoài Ceph và tắt NFS là các quyết định riêng sau cùng | Kiểm kê bucket MinIO + dung lượng datastore hiện tại (read-only) |
| 2026-12-20 | **[XM]** MinIO: `movies` 53 GB (file phim của cinehome, ghi một lần, không tự tăng), `posters`/`raw`/`backups` rỗng → **không có backup nào trong MinIO** (R9 vẫn mở). NFS 261G/391G (70%); ES đã giảm 131 → 127 GB. Phát hiện `nfs-reuse-prepare.sh --apply --fresh-observability` sẽ `mv` thư mục `observability/` — nay là PVC Elasticsearch đang chạy | Sửa script: vòng dời chỉ còn `logging/`. Bản copy `check-nfs-volume.sh` trên NFS server cần thay hoặc không dùng cờ đó |
| 2026-12-20 | **[XM] Bước 0 Phase 9 triển khai** (push, 2 app auto-sync `Synced/Healthy`). `es-setup` Complete: `traces policy: True` (22 component template `@custom`), rollover sang `.ds-traces-apm-default-2026.12.19-000010` với policy `traces-apm-retention-2d`; 3 index cũ giữ policy mặc định. Collector rollout xong, không lỗi. Tốc độ ghi: 17 023 doc trong ~9 phút ≈ **113 nghìn/giờ**, trước đó ≈ 1.22 triệu/giờ (index 12-17: 52.9 triệu doc / ~43 giờ) → ~9%. ES green | Tiêu chí 1, 2, 3, 5 đạt; tiêu chí 4 (spanmetrics Grafana) chờ người dùng xem; tiêu chí 6 kiểm khoảng 12-30 |
| 2026-12-20 | **[XM] Datastore hiện tại** (vSphere): datastore1 148.37/617 GB trống (24.0%), datastore2 103.68/745 (13.9%), datastore3 286.24/745 (38.4%), datastore4 207.87/953.75 (21.8%). VM NFS `npd-storage` (provisioned 402 GB) nằm trên **datastore2** cùng `npd-worker03/04`. Giữ ngưỡng ≥ 20% trống: chỉ nới được ~+17 GB mỗi OSD (giới hạn bởi datastore4) → không đáng kể. Tắt NFS chỉ trả chỗ cho datastore2, không giúp datastore1/4 | Đề xuất (chưa duyệt): MinIO chuyển với Ceph ~69% (dưới `nearfull` 85%); mở rộng OSD là việc sau khi tắt NFS (cần dời VM khác sang datastore2 để giải phóng datastore1/4 — quyết định riêng) |
| 2026-12-20 | Tab VMs của datastore liệt kê mọi VM có **bất kỳ file nào** trên datastore đó: datastore1 hiện cả `npd-storage` (đĩa ở datastore2) và cả 3 `npd-storage01..03`; datastore4 hiện `npd-storage02`, F5-LB, lab-ai, npd-master, npd-worker01 → nhiều VM trải trên nhiều datastore. Không suy ra được đĩa nào nằm ở đâu | **[CX]** Cần đường dẫn từng hard disk của 3 storage VM để xác nhận 3 OSD disk nằm trên 3 datastore khác nhau (R2) |
| 2026-12-20 | **[XM] Mapping đĩa** (Edit Settings + tab Files): `npd-storage01` OS + OSD trên **datastore3**, `npd-storage02` trên **datastore4**, `npd-storage03` trên **datastore1**; cả 6 VMDK Thick Provision Lazy Zeroed. OSD disk `npd-storage03` ở chế độ **Independent - Persistent** (không bị VM snapshot), chưa thấy chế độ của storage01/02. Thư mục theo datastore: ds1 = storage03, worker05, ubuntu-24 (tắt), vCenter Server + ~25 GB ISO/tarball (RHCOS, OpenShift, RHEL 9.8 DVD 15 GB, Ubuntu); ds2 = npd-storage (NFS), worker03, worker04; ds3 = bot, npd-route, storage01, worker02, ubuntu24-golden-template; ds4 = F5-LB, lab-ai, npd-master, worker01, storage02. VM hiện ở tab VMs của ds1 có lẽ do CD-ROM trỏ ISO trên ds1 | R2 mức VMDK đạt (3 OSD trên 3 datastore); đĩa vật lý/RAID dưới datastore vẫn **[CX]**. Đường mở rộng sau khi tắt NFS: Storage vMotion worker05 (ds1 → ds2) và worker01 (ds4 → ds2) → nới mỗi OSD ~+130 GB với ≥ 20% trống (chưa duyệt) |
| 2026-12-20 | Chuẩn bị **đợt 1** Phase 9 (chưa apply): quy trình mỗi app = commit A (bỏ `automated`) → dừng workload → Job copy busybox `cp -a` + md5 (`scripts/rook-ceph-copy-pvc.sh`, từ chối nếu còn pod mount PVC) → annotation `IgnoreExtraneous`/`Prune=false` cho PVC NFS cũ → commit B (`existingClaim` / đổi tên `volumeClaimTemplate`) → Sync tay trên Argo UI → commit C (bật lại `automated`). 4 PVC `ceph-rbd` tên `*-ceph` tạo tay từ `manifests/rook-ceph/migration/wave1-pvcs.yaml` (Argo không quản lý). Chart Ollama thêm `persistence.existingClaim` (mặc định rỗng, render không đổi) | `11-migration.md` mục 5; chờ duyệt đợt 1 |
| 2026-12-20 | **[XM] Đợt 1 bước 5.3**: `HEALTH_OK`, `ceph-rbd-pool` MAX AVAIL 142 GiB; PSA `ai-security-lab` = `baseline` (cho phép pod copy chạy root), `monitoring`/`platform` không áp. Sửa `wave1-pvcs.yaml` (label `npd.io/migrated-from` > 63 ký tự → annotation). Tạo 4 PVC `ceph-rbd` → `Bound` (4 image `csi-vol-*`). Mốc Ollama: pod trên npd-worker05, `qwen2.5:3b` 1.9 GB, `/root/.ollama` 1.8G | Ollama: chờ push commit A (tạm bỏ `automated` của `ai-lab-ollama`) |
| 2026-12-20 | **[XM] Ollama bước 1–3**: repo triển khai là clone `AI-Cyber-Defense-Platform-sha1`, Argo đọc nhánh `main` (commit A push lên `main`). `automated=` rỗng, app `Synced/Healthy`. Scale `ollama` về 0, Job `pvc-copy-9c2c866b`: 1 884 736 KiB, 15 entry nguồn = đích, 8 file md5 khớp, owner/mode gốc `0:0 2777`, 14 s, `VERIFY_OK`. Cảnh báo PSA `restricted` (chỉ warn; enforce `baseline`) → script thêm `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false` | Bước 4 (annotation PVC NFS) + commit B (`existingClaim: ollama-models-ceph`) |
| 2026-12-20 | **[XM] Ollama cutover** (commit B + Sync tay): pod mới trên npd-worker05 mount `ollama-models-ceph` (`/dev/rbd0` 20G, dùng 1.8G), `qwen2.5:3b` 1.9 GB còn nguyên (hook pull chạy lại, chỉ cập nhật manifest). PVC NFS `ollama-models` vẫn `Bound` (annotation `IgnoreExtraneous` + `Prune=false`), không pod nào dùng. App `Synced/Healthy` | Commit C (khôi phục `automated`) + xoá Job `pvc-copy-9c2c866b` → đóng Ollama |
| 2026-12-20 | **Ollama xong** (người dùng xác nhận, đã commit C). Chuẩn bị Grafana + Alertmanager: commit A sửa `argocd/applications/observability/kube-prometheus-stack.yaml` (comment khối `automated`; app này cũng quản Prometheus nên cả stack tạm không tự sync) | Chờ push commit A, rồi mốc + dừng + copy |
| 2026-12-20 | **[XM] Grafana + Alertmanager bước 0–4**: mốc Grafana `grafana.db` 2.4 MB, 50.8M, strategy **RollingUpdate**; Alertmanager 0 silence, 8K, template PVC tên mặc định. Commit A có hiệu lực (`automated=` rỗng). Scale Grafana 0 + patch Alertmanager `replicas: 0`. Job `pvc-copy-de49f7f0` (Grafana): 51 980 KiB, 658 entry = 658, 547 file md5 khớp, `472:472 2777`; Job `pvc-copy-7fa0e456` (Alertmanager): 4 entry, 2 file, `0:2000 2777`; cả hai `VERIFY_OK`. Annotation PVC NFS Grafana. Prometheus không restart (76d) | Commit B: Grafana `existingClaim` + **`deploymentStrategy: Recreate`** (RWO RBD: RollingUpdate sẽ kẹt Multi-Attach ở lần rollout sau); Alertmanager template `alertmanager-ceph-db` + `ceph-rbd` |
| 2026-12-20 | **[XM] Sync commit B (`c312b89`)**: Alertmanager OK — StatefulSet tạo lại với template `alertmanager-ceph-db`/`ceph-rbd`, pod mount `/dev/rbd0` tại `/alertmanager`, `amtool config routes` đủ route telegram/aiops; Prometheus không restart (76d). Grafana **SyncFailed**: `spec.strategy.rollingUpdate: Forbidden: may not be specified when strategy type is 'Recreate'` — client-side apply giữ khối `rollingUpdate` (25%/25%) API server điền sẵn; Deployment vẫn replicas 0, claim NFS. PVC NFS Grafana `PruneSkipped` (annotation đúng). Ghi rủi ro vào `11-migration.md` 5.7 | `kubectl patch` thay cả `/spec/strategy` bằng `{type: Recreate}` (khớp Git), rồi Argo retry/Sync |
| 2026-12-20 | **[XM] Grafana cutover xong**: sau patch strategy, Argo retry tự thành công (`op=Succeeded`, `Synced/Healthy`). Strategy `{"type":"Recreate"}`; pod mount `kube-prometheus-stack-grafana-ceph` (`/dev/rbd1`, 50.8M — khớp mốc); `grafana.db` 2465792 byte = mốc. Commit C: khôi phục `automated` (prune false, selfHeal true) trong `kube-prometheus-stack.yaml` | Push commit C; xoá Job `pvc-copy-de49f7f0`, `pvc-copy-7fa0e456`; tiếp Jenkins |
| 2026-12-20 | **Grafana + Alertmanager xong**: xoá 2 Job copy; `monitoring` còn 2 PVC NFS (dự phòng) + 2 PVC Ceph, đều `Bound`. Chuẩn bị Jenkins: commit A comment khối `automated` trong `argocd/applications/platform/jenkins.yaml`. Rủi ro phát hiện: image `jenkins/jenkins:lts-jdk17` + `pullPolicy: Always` (tag trôi) → lần khởi động lại sau cutover có thể kéo bản LTS mới hơn (nâng cấp Jenkins ngoài ý muốn, lệch plugin ghim) | Chờ push commit A; ghi mốc phiên bản Jenkins đang chạy trước khi dừng |
| 2026-12-20 | **[XM] Mốc Jenkins**: StatefulSet replicas 1, `RollingUpdate` (StatefulSet xoá pod cũ trước → không kẹt Multi-Attach); Jenkins **2.541.3**, digest `sha256:cce1eeb7…3c2d` — Docker Hub xác nhận `2.541.3-lts-jdk17` và `lts-jdk17` cùng digest này; 6 job; `/var/jenkins_home` 673M; PVC `jenkins` (NFS) + `jenkins-ceph` đều `Bound`; không có agent pod (không build đang chạy). Commit C Grafana và commit A Jenkins đã lên main nhưng Argo chưa refresh app cha | Commit B Jenkins: `persistence.existingClaim: jenkins-ceph`; ghim image `2.541.3-lts-jdk17` + `pullPolicy: IfNotPresent` (cùng digest → không đổi phiên bản) |
| 2026-12-20 | **[XM] Jenkins bước 0–4**: refresh app cha → Grafana `automated` đã bật lại, `Synced/Healthy`; Jenkins `automated=` rỗng. Scale `sts/jenkins` 0 (pod xoá xong). Job `pvc-copy-087a0281`: 688 336 KiB, 26 s, 11 936 entry = 11 936, 8 288 file md5 khớp, `1000:1000 2777`, `VERIFY_OK`. Annotation PVC NFS `jenkins` (IgnoreExtraneous, Prune=false) | Push commit B → Refresh → App Diff → Sync thủ công |
| 2026-12-20 | **[XM] Jenkins sync sai revision**: commit B (`a0c0d32`) đã lên main nhưng Sync chạy trên revision cũ → StatefulSet về replicas 1 với `lts-jdk17` + PVC NFS `jenkins` (`df` = `10.100.1.180:/shares/registry/platform/jenkins`), Jenkins "fully up" 18:18 UTC, app `OutOfSync`. Jenkins đã ghi tiếp vào NFS sau lần copy (du 673M → 604M; nhiều khả năng do init container cài lại plugin, `overwritePlugins: true`) → bản Ceph lỗi thời, không dùng. Script copy thêm `--clean-target` (dọn PVC đích trước khi chép) và `VERIFY_FAILED` khi số entry đích ≠ nguồn | Dừng lại Jenkins, xoá Job cũ, copy lại với `--clean-target`, kiểm revision trước khi Sync |
| 2026-12-20 | **[XM] Jenkins copy lại**: App Diff đã thấy `claimName: jenkins` → `jenkins-ceph`. Job `pvc-copy-087a0281` với `--clean-target`: xoá 55 entry cấp 1 ở đích, nguồn 11 682 entry / 617 592 KiB (khác lần đầu 11 936 vì Jenkins đã ghi tiếp trên NFS), chép 23 s, 8 126 file md5 khớp, entry nguồn = đích = 11 682, `1000:1000 2777`, `VERIFY_OK` | Sync thủ công → kiểm tra → commit C (bật `automated`) |
| 2026-12-20 | **[XM] Jenkins cutover xong**: image `2.541.3-lts-jdk17` digest `cce1eeb7…` (không đổi phiên bản); `jenkins-home -> jenkins-ceph`, `/dev/rbd0` 7.8G dùng 603M; 6 job; "fully up" 18:30 UTC; app `Synced/Healthy`. Commit C: khôi phục `automated` trong `platform/jenkins.yaml` | Push commit C; xoá Job `pvc-copy-087a0281`; kiểm UI (SSO, 6 job, chạy 1 pipeline); đợt 1 hoàn tất |
| 2026-12-20 | **Bắt đầu đợt 2 (Harbor)** theo thứ tự đã duyệt. Đọc cluster (chỉ đọc) + chart `harbor` 1.15.0: 4 PVC (`harbor-registry` 30Gi, `harbor-jobservice` 1Gi, `database-data-harbor-database-0` 2Gi, `data-harbor-redis-0` 1Gi, đều `nfs-csi`); registry/jobservice là Deployment, database/redis là StatefulSet. Harbor là nguồn image của ~25 Deployment (`npd-banking`, `npd-shop`, `npd-movie`, `npd-fineract`, `ai-security-lab`) → dừng Harbor có thể gây `ImagePullBackOff` tạm thời cho pod khởi động lại. Chart hỗ trợ `existingClaim` cho cả 4; StatefulSet mất `volumeClaimTemplates` → phải xoá StatefulSet (giữ PVC) trước Sync. Soạn: `wave2-harbor-pvcs.yaml` (registry-ceph 40Gi), commit A (`automated` của `platform/harbor.yaml`), runbook mục 6 | Người dùng chạy mốc + `ceph df`, apply 4 PVC, push commit A |
| 2026-12-20 | **[XM] Mốc Harbor dừng vì `MON_CLOCK_SKEW` lớn**: Ceph dùng 3.2 GiB (2.66% raw), Harbor 5 Deployment + 2 StatefulSet, 4 PVC đúng kiểm kê. `ceph time-sync-status`: mon.b −22 742 s, mon.c −152 s so với leader mon.a. Giờ thật (UTC, so với master 07:18:48): **storage01 đúng**; **storage02 nhanh ~22 733 s, storage03 nhanh ~22 580 s** (chrony `System time … fast of NTP time`) → leader mon.a nằm trên node sai giờ. Log chrony: `Forward time jump detected!` (storage02 13:43; storage03 13:11, 13:15) và storage03 từng bị step −24 968 s; bước nhảy ≈ +7 h = giờ địa phương UTC+7 ghi như UTC. Chrony chạy đúng (nguồn tốt, `makestep 1 3` → sau 3 lần cập nhật đầu chỉ slew ~0.083 s/s, mất nhiều ngày). `vmware-toolbox-cmd timesync status` = Disabled (chỉ tắt đồng bộ định kỳ, không tắt đồng bộ một lần theo sự kiện). Nghi: đồng hồ ESXi đặt theo giờ địa phương, VMware Tools đồng bộ một lần vào VM khi có sự kiện (snapshot/stun/vMotion) | Kiểm giờ ESXi + lease node; `chronyc makestep` lần lượt storage03 → storage02 (kiểm quorum); phòng tái diễn: sửa NTP ESXi và/hoặc `makestep` không giới hạn số lần trên storage node (cần duyệt) |
| 2026-12-20 | **[XM] Nguyên nhân lệch giờ**: ESXi `10.100.1.11` hiển thị 9:20 PM khi giờ thật ~2:20 PM (UTC+7) → **đồng hồ host nhanh ~7 h, không có dịch vụ đồng bộ giờ** ("Time synchronization services are not in use"). Sự kiện vCenter: `npd-storage02` power on lúc 2:15 AM (giờ host), `npd-storage03` power on 6:01 AM, reconfigure (nối NIC) 6:07 AM và 7:31 AM. VM khởi động lấy giờ host (+7 h); chrony step lại trong 3 lần cập nhật đầu (storage03 −24 968 s), các lần VMware Tools đặt lại giờ sau đó chỉ còn được slew. Node ứng dụng dùng `systemd-timesyncd` (step khi lệch lớn) nên không bị. Soạn: `roles/common/tasks/time.yml` đổi `makestep 1.0 3` → `makestep 1.0 -1` | Duyệt: (1) `chronyc makestep` storage03 → storage02; (2) bật NTP trên ESXi; (3) chạy `time-sync.yml` với cấu hình mới |
| 2026-12-20 | **[XM] Sự cố khi chỉnh giờ**: `chronyc makestep` storage03 (07:28:34 UTC, peon mon.c) không ảnh hưởng, quorum `a,b,c`. Step storage02 (07:28:47, node của **leader mon.a**, lùi ~6.3 h) → OSD bị đánh dấu down/up nhiều lần, **129/129 PG `peering` (I/O RBD treo) từ ~07:29 đến ~07:32:27**, sau đó `active+undersized+degraded` ~45 s, `active+clean` 07:33:15, `HEALTH_OK` 07:33:31 (`MON_CLOCK_SKEW` cleared). Ảnh hưởng thấy được: Grafana restart container 1 lần, `jenkins-0` chạy lại (pod mới). Bài học: không step lùi hàng giờ trên node đang giữ mon leader khi cụm đang phục vụ; trước khi step: `ceph osd set noout`, đẩy leader sang node đúng giờ (hoặc dừng client), step từng node, rồi `unset noout` | Kiểm Jenkins/Grafana + lỗi filesystem trên worker + `ceph crash ls`; sau đó việc (2) ESXi NTP và (3) `time-sync.yml` |
| 2026-12-20 | **[XM] Kiểm sau sự cố**: `ceph crash ls-new` rỗng (không daemon crash). Log mon: `osd.0` (storage01) bị 2 reporter báo failed lúc 07:32:19 (grace 32.9 s), tự `marked itself dead`, lên lại → giai đoạn `undersized+degraded`. `dmesg` worker: chỉ `INFO: task jbd2/rbdX blocked for more than 122/245 s` trên worker01 (Grafana, Alertmanager) và worker02 (Jenkins) — đúng khoảng treo, **không có `EXT4-fs error` hay `I/O error`**. `jenkins-0` tạo lại trên worker02: rbd0 unmount/mount sạch, `2/2 Running`; Grafana container trước đó kết thúc exit 137 (bị kill khi probe lỗi). Không cần `fsck` | Việc (2) ESXi NTP, (3) `time-sync.yml`; sau đó quay lại Harbor |
| 2026-12-20 | **[XM] Chặn lệch giờ tái diễn** (người dùng duyệt cả hai): bật NTP trên ESXi `10.100.1.11`; chạy `time-sync.yml` (commit `38ea4a7`) → 3 storage node `makestep 1.0 -1`, chrony lệch < 1 ms; `date -u` ba node khớp master (07:41); Ceph `HEALTH_OK` | Quay lại Harbor bước 1 (commit A `38e140e` đã trên main) |
| 2026-12-20 | **[XM] Harbor bước 1–5**: `automated=` rỗng; 4 PVC Ceph `Bound` (registry 40Gi, jobservice 1Gi, database 2Gi, redis 1Gi). Dừng 5 Deployment + 2 StatefulSet (không còn pod `app=harbor`). Copy: redis `pvc-copy-aa16cc34` 2 entry `999:999`; jobservice `pvc-copy-06611229` 740 entry `10000:10000`; database `pvc-copy-8555bd03` 1 610 entry, 74 MB, `999:999`; registry `pvc-copy-5ae3bef7` 12 090 entry, 20.3 GiB, **260 s**, 4 990 file md5 khớp, `10000:10000` — cả 4 `VERIFY_OK`. Annotation `harbor-registry`, `harbor-jobservice`. Commit B soạn + render thử (`helm template` chart 1.15.0): không còn PVC/`volumeClaimTemplates`, 4 `claimName` `*-ceph`, registry + jobservice `Recreate` + `rollingUpdate: null`. Chart sinh secret nội bộ ngẫu nhiên khi không `lookup` được (Argo) → diff thêm Secret `harbor-core`/`harbor-jobservice`/`harbor-registry`, các thành phần nhận giá trị mới cùng lúc | Push commit B → kiểm revision + App Diff → xoá StatefulSet `harbor-database`, `harbor-redis` → Sync |
| 2026-12-20 | **[XM] Harbor cutover xong** (Sync ~08:35 UTC; Harbor dừng ~07:56 → ~08:37, ~40 phút tính cả chờ duyệt commit B): 7 pod `Running`; 4 pod mount đúng `harbor-{registry,jobservice,database,redis}-ceph`; registry `/dev/rbd1` 39G dùng 20G; database `/dev/rbd2` 74M, Postgres "shut down at 07:56:09" → khởi động sạch; `/api/v2.0/health` mọi thành phần `healthy`; app `Synced/Healthy`. jobservice restart 3 lần lúc khởi động (chờ core/redis), sau đó ổn. Ghi nhận ngoài phạm vi: Postgres Harbor nhận kết nối `user "banking"` (role không tồn tại) — chỉ 1 lần, không lặp lại sau ~3 phút; không có pod postgres/banking nào lỗi → nhiều khả năng một kết nối cũ tới IP pod (10.0.0.121) vừa được cấp lại, không cần xử lý. Commit C: khôi phục `automated` trong `platform/harbor.yaml` | Người dùng kiểm UI + `docker pull` + `ImagePullBackOff`; push commit C; xoá 4 Job copy |
| 2026-12-20 | **Đợt 2 (Harbor) xong**: commit C có hiệu lực (`automated` prune false/selfHeal true, `Synced/Healthy`); xoá 4 Job copy; `platform` còn 4 PVC NFS Harbor (dự phòng) + 4 PVC Ceph, đều `Bound`; không pod nào `ImagePullBackOff`/`ErrImagePull` | Đợt 3: Prometheus (chờ duyệt cách làm) |
| 2026-12-20 | **Bắt đầu đợt 3 (Prometheus)** — người dùng duyệt. Soạn: `wave3-prometheus-pvcs.yaml` (`prometheus-ceph-db-prometheus-kube-prometheus-stack-prometheus-0`, 20Gi cho `retentionSize: 18GB`), commit A (comment `automated` trong `observability/kube-prometheus-stack.yaml`), runbook mục 7 (cách làm giống Alertmanager: đổi tên `volumeClaimTemplate`) | Mốc + apply PVC + push commit A |
| 2026-12-20 | **[XM] Prometheus bước 0–4**: mốc — pod 76d trên worker04, `/prometheus` 7.3G, dữ liệu xa nhất 2026-12-13T06:00Z, 95 target `up`, 0 `down`, CR `replicas=1`, template không tên; Ceph `HEALTH_OK`. Commit A có hiệu lực; PVC Ceph `Bound`. Patch CR `replicas: 0` (pod xoá). Job `pvc-copy-bdbaa421`: 194 entry = 194, 7.27 GiB trong **109 s**, 129 file md5 khớp, `0:2000 2777`, `VERIFY_OK`. Commit B: `storageSpec.volumeClaimTemplate.metadata.name: prometheus-ceph-db`, `storageClassName: ceph-rbd` | Push commit B → kiểm values trong Application → App Diff → Sync |
| 2026-12-20 | **[XM] Prometheus cutover xong** (người dùng xác nhận): commit B (`fa98a37`) lên main nhưng chưa Sync → Prometheus dừng lâu hơn dự kiến; Sync riêng Prometheus CR. Pod `prometheus-kube-prometheus-stack-prometheus-0` chạy từ 09:14:05 UTC trên worker04, 3 container ready, 0 restart, mount `prometheus-ceph-db-prometheus-kube-prometheus-stack-prometheus-0`. Commit C: khôi phục `automated` trong `observability/kube-prometheus-stack.yaml`. Bài học bổ sung cho 5.7: sau push commit B phải bấm Sync ngay, mọi phút trễ là thời gian dừng | Push commit C; xoá Job `pvc-copy-bdbaa421`; đợt 4 Redis/RabbitMQ/Kafka |
| 2026-12-20 | **[XM] Phạm vi còn lại**: người dùng yêu cầu chuyển hết trừ MinIO. Duyệt: (1) **ngoại lệ Redis** — được xoá từng PVC NFS `redis-data-redis-ha-node-N` (SC `nfs-csi` `Retain` → PV + dữ liệu NFS giữ lại) vì chart Bitnami cố định tên template và 3 replica không dùng được `existingClaim`; (2) Kafka chuyển online qua JBOD + Cruise Control, trước hết `deleteClaim: false`; (3) Vault: người dùng tự unseal; (4) PostgreSQL chạy bất kỳ lúc nào (lab). ES chờ ~12-30 vì capacity | Mục 8, 9 `11-migration.md`; commit A đợt 4 |
| 2026-12-20 | **[XM] Đợt 4 commit A có hiệu lực** (`73514c8`): `infra-rabbitmq`, `platform-vault` `automated=` rỗng. Mốc: RabbitMQ 4 queue 0 message, 1 user; Vault Sealed=false, Shamir 1/1. Commit B chuẩn bị: RabbitMQ `claimName: rabbitmq-data-ceph` + bỏ PVC NFS khỏi Git; Vault `dataStorage.enabled: false` + `server.volumes` `vault-data-ceph` (helm template 0.28.1: StatefulSet không còn `volumeClaimTemplates`) | Apply PVC, dừng, copy, commit B |
| 2026-12-20 | **[XM] Đợt 4 copy xong**: thực tế RabbitMQ 248K, Vault 1.3M. Ceph trước đợt: 32 GiB stored, raw 99/450 GiB (22%), pool MAX AVAIL 109 GiB. 2 PVC Ceph Bound; RabbitMQ scale 0, xoá StatefulSet `vault` (PVC `data-vault-0` giữ). Job `pvc-copy-fbf212fc` (rabbit, 61 entries) và `pvc-copy-365419d4` (vault, 339 entries, owner 100:1000 mode 2777 giữ nguyên) đều `VERIFY_OK`; `rabbitmq-data` đã annotate `IgnoreExtraneous` + `Prune=false` | Push commit B, Sync, unseal |
| 2026-12-20 | **[XM] Đợt 4 cutover xong**: thay đổi commit B thực tế nằm trong `6ea552a` (message nhầm "commit A"), `b4b7179` chỉ docs; Argo ở `b4b7179` trước Sync. RabbitMQ `rabbitmq-data-ceph` `/dev/rbd2`, 4 queue/1 user khớp, client banking kết nối lại; Vault `vault-data-ceph` `/dev/rbd0`, unseal, Sealed=false. `infra-rabbitmq` Synced/Healthy; `platform-vault` OutOfSync chỉ ở webhook `caBundle` (lệch có sẵn của chart). Commit C: bật lại `automated` cả hai + `ignoreDifferences` caBundle cho Vault | Xoá Job `pvc-copy-fbf212fc`, `pvc-copy-365419d4`; đợt 5 PostgreSQL |
| 2026-12-20 | **[XM] Đợt 4 đóng**: commit C (`76d45d3`) có hiệu lực, 2 app `automated` + Synced/Healthy, webhook `caBundle` còn (1136 ký tự), Job copy đã xoá. **Đợt 5 PostgreSQL chuẩn bị**: thực tế 3.9G mỗi pod (fineract_default 2.8 GB, banking 850 MB); PVC Ceph 15Gi; read replica dùng PVC rỗng để tự `pg_basebackup`; `helm template` 15.5.32 với `existingClaim` OK | Mục 10 `11-migration.md`; commit A đợt 5 |
| 2026-12-20 | **[XM] Đợt 5 PostgreSQL cutover xong**: copy `pvc-copy-a6dcb1d8` `VERIFY_OK` (3.9 GiB/55 s); primary `postgres-ha-primary-ceph`, read replica `postgres-ha-read-ceph` tự basebackup + `streaming`; `count(*)` banking và kích thước 12 DB khớp; Synced/Healthy. Primary không shutdown sạch (grace 30 s) → crash recovery 0.3 s, thống kê reset (`n_live_tup` 0, đã `ANALYZE` banking). Commit C: bật lại `automated` | Đợt 6 Redis |
| 2026-12-20 | **[XM] Đợt 5 đóng** (`04b9b04`): `infra-postgres` `automated` + Synced/Healthy; `vacuumdb --all --analyze-only` xong; Job copy đã xoá. **Đợt 6 Redis chuẩn bị**: master `node-1`, 54M/node, AOF bật, `dbsize` 12421; StatefulSet PVC retention Retain. Cách: đổi `storageClass` → xoá StatefulSet `--cascade=orphan` + Sync → từng node xoá PVC NFS (PV `Released` giữ dữ liệu) + xoá pod → full-sync; master sau cùng sau `sentinel failover` | Mục 11 `11-migration.md`; commit A đợt 6 |
| 2026-12-20 | **[XM] Đợt 6 Redis cutover xong**: commit B `158484f` (Argo cần refresh 2 lần mới thấy); StatefulSet tạo lại `--cascade=orphan`, không pod nào restart; 3 node chuyển lần lượt (failover master `node-1` → `node-0`), 3 PVC `ceph-rbd`, `dbsize` 12361 đồng nhất, Sentinel thống nhất; 3 PV NFS `Released` giữ dữ liệu (ngoại lệ đã duyệt). Commit C: bật lại `automated` | Đợt 7 Kafka |
| 2026-12-20 | **[XM] Đợt 7 Kafka chuẩn bị**: tài liệu Strimzi 0.46.1 xác nhận đổi volume `kraftMetadata` (rolling, tạo lại log) và `KafkaRebalance` `remove-disks`. Phát hiện `deleteClaim: true` trong `values.yaml` — phải đặt `false` trước khi bỏ volume. Chart thêm `nodePool.storage.volumes` + `cruiseControl` (render không đổi) | Mục 12 `11-migration.md`; commit A đợt 7 |
| 2026-12-20 | **[XM] Đợt 7 commit A có hiệu lực** (`9861598`): `infra-kafka` `automated=` rỗng; `infra-redis` commit C `automated` + Synced/Healthy. Mốc Kafka: Ready, KRaft, clusterId `n1yOEdG2SuS58OX05BgOgg`, nodeIds [0,1,2]; volume 0 mỗi broker 93M, 61 thư mục partition; under-replicated 0, offline 0; 2 topic (5 partition, RF 3). Commit B1: volume 1 `ceph-rbd` + `kraftMetadata`, `deleteClaim: false` cả hai, Cruise Control; `wave7-kafka-rebalance.yaml` (`remove-disks` broker 0–2 volume 0) | Push B1, Sync, chờ rolling |
| 2026-12-20 | **[XM] Đợt 7 B1 xong**: Sync ghim `c91e0c3`; 3 PVC `data-1-*` `ceph-rbd`, `__cluster_metadata` trên volume 1, Cruise Control 1/1, Kafka `Ready`, under-replicated 0 | Apply `KafkaRebalance` |
| 2026-12-20 | **[XM] Sự cố đợt 7** (mục 12.4 `11-migration.md`): `remove-disks` approve 16:26:40Z, dời song song 3 broker; xoá thư mục `*-delete` trên NFS vướng file `.nfs*` → ~16:29:56Z volume 0 offline trên cả 3 broker → partition orders/payments ISR 1 hoặc mất leader, producer không ghi được. Khôi phục bằng restart tuần tự broker 0 → 1 → 2: 10/10 partition có leader, ISR 3, Kafka `Ready`, banking/shop bình thường; không mất dữ liệu | Duyệt cách làm tiếp (mục 12.5: từng broker, giới hạn song song) |
| 2026-12-20 | **[XM] Duyệt cách làm tiếp đợt 7**: người dùng chọn dời từng broker (`wave7-kafka-rebalance-broker<N>.yaml`, tối đa 2 partition song song, lỗi thì restart đúng broker đó) và xoá CR `wave7-remove-nfs-disks` | Broker 0 |
| 2026-12-20 | **[XM] Đợt 7 broker 0 lần 1**: proposal 58 lần dời trong broker, 0 dời giữa broker; approve 17:11Z, dời 6 partition rồi `data-0` broker 0 offline lúc 17:12:26Z (`.nfs*` = 2); broker 1, 2 không ảnh hưởng. Bổ sung (mục 12.5): `log.segment.delete.delay.ms` = 7 ngày qua `kafka.config` của `infra-kafka` để Kafka không xoá thư mục cũ trên NFS khi đang chạy; bỏ ở commit B2 | Restart broker 0, Sync cấu hình, tạo lại rebalance broker 0 |
| 2026-12-20 | **[XM] Đợt 7 dời dữ liệu xong**: `log.segment.delete.delay.ms` cập nhật động (`71c73d3`, không restart); broker 0 (51), 1, 2 (58 mỗi broker) dời hết sang volume 1 lúc 18:01Z, không offline, under-replicated 0. Commit B2: bỏ volume 0 + tắt Cruise Control, giữ delay; commit B3 mới bỏ delay (mục 12.5) | Xoá 3 `KafkaRebalance`, push B2, Sync, chờ rolling |
| 2026-12-20 | **[XM] Đợt 7 Kafka cutover xong**: B2 rolling 3 node; mỗi broker chỉ gắn `data-1-*` (`ceph-rbd`), 130 partition, under-replicated 0, offline 0, Kafka `Ready`; PVC NFS `data-0-npd-kafka-dual-role-{0,1,2}` (`pvc-c78294be…`, `pvc-a1f4cd26…`, `pvc-c43eca69…`) giữ lại, chứa thư mục `*-delete`. Commit B3 + C: bỏ `log.segment.delete.delay.ms`, bật lại `automated` | Push B3 + C; kiểm Cruise Control deployment đã bị xoá |
| 2026-12-20 | **[XM] Đóng đợt 7 Kafka**: B3 + C `738182d` Synced/Healthy, `automated` bật lại, Cruise Control đã xoá. Delay 7 ngày còn trong file tĩnh pod (rolling B2 trước B3) → Strimzi lặp unset mỗi reconcile; sửa bằng `strimzi.io/manual-rolling-update=true` trên StrimziPodSet. Sau rolling: không còn delay, under-replicated 0, offline 0, Kafka `Ready` | Đợt 8 ES (~12-30); quyết định cuối về NFS (PVC Kafka `data-0-*`, PV Redis `Released`, PVC NFS các đợt trước) |
| 2026-12-20 | **[XM] Bỏ hẳn NFS** (người dùng sẽ xoá VM NFS, không cần backup). Duyệt: MinIO chuyển sang Ceph; ES bỏ trace cũ và chuyển sang Ceph ngay (không chờ 12-30); default SC → `ceph-rbd` (bỏ quy tắc giữ default); xoá 16 PVC NFS cũ + 3 PV Redis `Released`; gỡ `nfs-csi`/`csi-driver-nfs`/monitoring NFS. Kế hoạch 5 giai đoạn | Mục 13 `11-migration.md`; giai đoạn 1–2 |
| 2026-12-21 | **[XM] MinIO trên Ceph**: default SC `ceph-rbd` (`6fa16f7`); MinIO copy 53 GB `VERIFY_OK`, chạy trên `minio-data-ceph` (`/dev/rbd6`), `automated` bật lại. Sync commit B trong lúc copy (đã scale 0 kịp, không pod nào mount); MinIO gián đoạn ~15,5 h. ES: 3 index trace cũ = 118 GB, còn ~10 GB sau khi xoá → nodeSet `ceph` (`ceph-rbd` 30Gi) | Xoá 3 index trace cũ, push nodeSet mới; xoá 16 PVC NFS cũ (giai đoạn 2 chưa chạy) |
| 2026-12-21 | **[XM] Elasticsearch trên Ceph**: xoá 3 index trace cũ (118 GB), ECK dời 186 shard (9,7 GB) sang nodeSet `ceph` (`ceph-rbd` 30Gi) online, `green`/`Ready`; PVC NFS bị ECK xoá, PV `Released`. Không còn ứng dụng nào dùng NFS. Commit D gỡ `csi-driver-nfs`, SC `nfs-csi`, scrape + alert NFS khỏi Git | Xoá mọi PV/PVC `nfs-csi`, kiểm mount NFS trên node, xoá tay Application/SC/ScrapeConfig, rồi tắt VM NFS |
| 2026-12-21 | **[XM] NFS gỡ khỏi cluster**: không còn PV/PVC `nfs-csi`, driver `nfs.csi.k8s.io`, SC `nfs-csi`, ScrapeConfig `nfs-server` (commit `af2f45a`). Lần xoá đầu trước khi push bị `selfHeal` tạo lại — không ảnh hưởng ứng dụng | Kiểm mount NFS trên 10 node (`kubectl debug node`), tắt VM `npd-storage` vài ngày rồi mới xoá |
| 2026-12-19 | Phase 5 chuẩn bị: values 3 chart, AppProject `storage`, 4 Application sync thủ công, pool manifest, `audit-firewall.yml`; render + dry-run OK, chart mặc định `rook-ceph-cluster` sẽ tạo **default StorageClass** `ceph-block` — đã ghi đè `cephBlockPools: []` | `06-rook-ceph-deployment.md`; chưa cài |

Các mục 13.1, 13.5, 13.6, 13.8, 13.9, 13.10 vẫn đang chờ thông tin.
