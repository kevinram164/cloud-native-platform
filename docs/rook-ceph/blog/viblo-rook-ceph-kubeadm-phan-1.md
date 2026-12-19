# Xây dựng Persistent Storage "kiểu ODF" bằng Rook-Ceph trên cụm Kubernetes kubeadm (Phần 1: Thiết kế và triển khai)

> Bài viết ghi lại quá trình thực tế đưa Rook-Ceph vào một cụm Kubernetes đang chạy production-lab, với mục tiêu thay thế dần NFS. Mọi IP, tên miền, credential đã được lược bỏ. Phần 1 tập trung vào **thiết kế, chuẩn bị node, lập lịch và triển khai bằng GitOps**. Phần 2 sẽ nói về StorageClass, snapshot, monitoring, backup và migrate dữ liệu từ NFS.

---

## 1. Bối cảnh: vì sao rời NFS?

Cụm Kubernetes (kubeadm v1.34, Cilium, Argo CD) đang dùng **một NFS server duy nhất** qua `csi-driver-nfs` cho toàn bộ PVC: PostgreSQL, Vault, Redis, RabbitMQ, Jenkins, Grafana…

NFS đơn giản và đã chạy ổn, nhưng có ba vấn đề:

| Vấn đề | Hệ quả |
|--------|--------|
| Một server, một ổ dữ liệu | NFS chết = mọi stateful workload chết cùng lúc |
| Database chạy trên file NFS | Dễ gặp vấn đề locking/fsync, hiệu năng không ổn định |
| Không có snapshot, quota, expansion "chuẩn CSI" | Backup/restore và mở rộng volume phải làm tay |

Mục tiêu: dựng một lớp storage giống **OpenShift Data Foundation (ODF)** — vốn chính là Ceph + Rook đóng gói — gồm block (RBD, RWO), file (CephFS, RWX), dynamic provisioning, expansion, snapshot, monitoring. Và quan trọng nhất: **migrate từ NFS mà không mất dữ liệu, downtime tối thiểu**.

## 2. Ràng buộc và những điều phải nói thẳng

Trước khi vẽ kiến trúc, cần thống nhất các ràng buộc — đây là phần nhiều bài hướng dẫn bỏ qua.

- **Chỉ có một host ESXi vật lý.** Ba storage VM vẫn nằm trên cùng một máy chủ. Ceph replica 3 bảo vệ khi **một VM/một datastore** hỏng, **không** bảo vệ khi cả host chết. Đừng gọi đây là "HA vật lý".
- **Replication không phải backup.** Xoá nhầm PVC, ransomware, lỗi ứng dụng ghi rác — Ceph sẽ "trung thành" nhân bản cái sai ra 3 bản. Backup là một hạng mục riêng.
- **Không được ảnh hưởng hệ thống đang chạy:** không đổi default StorageClass, không xoá PV/PVC, không đổi taint node hiện có, không tự động wipe đĩa, không dùng tag `latest`, không expose Ceph Dashboard ra Internet.
- **Mọi thay đổi phải có validation, rollback và tiêu chí chấp nhận**, và phải được phê duyệt từng bước.

Dự án được chia thành các phase: đánh giá hiện trạng → thiết kế → chuẩn bị node → lập lịch → triển khai Rook-Ceph → StorageClass/snapshot → kiểm thử → monitoring → GitOps hoá → backup/migrate.

## 3. Kiến trúc tổng thể

![Kiến trúc Rook-Ceph trên cụm kubeadm, một host ESXi](images/01-architecture.jpg)

### 3.1 Thành phần

| Lớp | Thành phần | Chạy ở đâu |
|-----|-----------|-----------|
| Hạ tầng | 3 VM storage, mỗi VM: 4 vCPU, 16 GB RAM (reserve 100%), OS disk 40 GB + data disk 150 GB, **mỗi VM trên một datastore khác nhau** | ESXi |
| Ceph daemon | 3 MON, 2 MGR (active/standby), 3 OSD (mỗi node 1 OSD) | Storage node |
| Điều khiển | Rook operator, ceph-csi-operator | Worker ứng dụng |
| CSI | RBD controller plugin (2 replica), RBD node plugin (DaemonSet) | Worker ứng dụng |
| Dữ liệu | Pool `ceph-rbd-pool`, replica 3, `min_size 2`, failure domain = host | — |

Dung lượng: 3 × 150 GB raw ⇒ **~150 GB khả dụng** (replica 3), ngưỡng vận hành khuyến nghị 70% ≈ 105 GB. Con số này nhỏ hơn NFS hiện tại, nên migrate sẽ **có chọn lọc** (database, Vault, Jenkins…), không chuyển toàn bộ.

### 3.2 Các quyết định thiết kế chính

| Quyết định | Lựa chọn | Lý do |
|-----------|---------|-------|
| Phiên bản | Rook **v1.21.4**, Ceph **v20.2.4 (Tentacle)** | Bản ổn định mới nhất tại thời điểm triển khai; ghim tag cụ thể |
| Mạng Ceph | **Host network** | Không đóng gói VXLAN (Cilium), MON có IP cố định, không phụ thuộc data path của CNI. Đổi lại: port Ceph lộ trên LAN nội bộ → cần audit firewall |
| Loại storage giai đoạn đầu | **Chỉ RBD**, hoãn CephFS | Workload cần migrate đều là RWO; bớt MDS giúp tiết kiệm RAM và giảm độ phức tạp |
| Storage node | **Dedicated** (taint riêng) | Ceph nhạy với thiếu RAM/CPU; tránh noisy neighbor hai chiều |
| Cách triển khai | **Helm chart chính thức + Argo CD**, sync thủ công | Đồng nhất với cách cụm đang quản lý mọi component |
| Datastore | 3 VM trên 3 datastore khác nhau | Để replica 3 thật sự nằm trên 3 vùng lưu trữ khác nhau (dù vẫn chung host) |

## 4. Chuẩn bị storage node

### 4.1 Cấu hình VMware — những chi tiết dễ quên

| Thiết lập | Giá trị | Vì sao |
|-----------|---------|--------|
| `disk.EnableUUID = TRUE` | Bật | Không bật thì Linux không có `/dev/disk/by-id/wwn-…` → không thể khai báo đĩa OSD bằng đường dẫn ổn định |
| Disk mode data disk | **Independent – Persistent** | Snapshot VM không được chụp đĩa OSD (snapshot làm OSD đóng băng, delta file phình to, không nhất quán ở mức cluster) |
| Memory | **Reserve all guest memory** | Không ballooning/swap ở hypervisor — OSD bị swap là OSD bị đánh dấu down |
| Memory Hot Plug | **Tắt** | Hot-add làm sai lệch allocatable và tắt vNUMA |
| CPU limit | Không đặt | Throttling làm trễ heartbeat OSD |

Bài học thực tế: chúng tôi phát hiện thiếu `disk.EnableUUID` nhờ **preflight check** của Ansible, trước khi bất cứ thứ gì được cài.

### 4.2 Bootstrap bằng Ansible, nguyên tắc "read-only trước"

Ba playbook chính: `preflight` → `bootstrap-storage` → `join-cluster`, và `validate-storage` để nghiệm thu.

- **Kiểm tra đĩa hoàn toàn chỉ đọc**: `lsblk`, `blkid -p`, `wipefs -n` (chỉ liệt kê), `pvs`, `findmnt`. Script từ chối đĩa nếu có partition, filesystem, signature, LVM, đang mount, sai kích thước hoặc **không có by-id**. Không có `wipefs -a`, `sgdisk --zap-all`, `dd`, `mkfs` nào trong automation.
- **Không bao giờ mặc định `/dev/sdb` là đĩa trống.** Đĩa OSD được khai báo theo `/dev/disk/by-id/wwn-…` cho từng node.
- **Đồng bộ phiên bản với node hiện có**: containerd, runc, kubeadm/kubelet được "discover" từ một worker đang chạy rồi ghim đúng version.
- **Kubelet reservation** (`systemReserved`/`kubeReserved`/`evictionHard`) chỉ áp cho storage node qua kubeadm patch — không sửa ConfigMap dùng chung.
- **Join token** tạo ngay lúc join, TTL ngắn, `no_log`, xoá sau khi dùng — không nằm trong Git hay log.
- **Taint đặt ngay lúc join** (`nodeRegistration.taints` trong `JoinConfiguration`) để không pod ứng dụng nào kịp lên node mới.

Một phát hiện đáng chú ý: các VM được clone từ template nên **SSH host key giống hệt nhau**. Preflight kiểm tra `machine-id` và `product_uuid` (bắt buộc khác nhau để Kubernetes nhận diện đúng node) và cảnh báo về host key.

## 5. Lập lịch: ai được chạy trên storage node?

![Phân bố pod theo taint, toleration và node affinity](images/02-scheduling.jpg)

### 5.1 Label và taint

| Loại | Key=Value | Mục đích |
|------|-----------|---------|
| Label | `node-role.kubernetes.io/storage=true` | Hiển thị role |
| Label | `storage=ceph` | Dùng cho node affinity của Ceph |
| Taint | `dedicated=storage:NoSchedule` | Chặn mọi pod không có toleration |

Cần **cả hai**: taint chỉ *đẩy* pod khác ra; toleration chỉ *cho phép* pod Ceph vào nhưng **không bắt buộc** nó vào. Muốn Ceph chỉ chạy trên storage node thì phải thêm `nodeAffinity storage In [ceph]`.

### 5.2 Ma trận đặt pod

| Thành phần | Chạy ở | Cơ chế |
|-----------|--------|--------|
| MON, MGR, OSD, crash collector, exporter | Storage node | `placement.all`: affinity `storage=ceph` + toleration `dedicated=storage` |
| Rook operator, ceph-csi-operator, CSI controller, toolbox | Worker ứng dụng | Không toleration |
| **RBD node plugin** | **Mọi node có pod dùng Ceph PVC** | Toleration `workload=ai` (có worker AI bị taint) + affinity `storage NotIn [ceph]` |
| Cilium, kube-proxy, node-exporter, fluent-bit | Mọi node | Đã tolerate tất cả |

Tại sao node plugin **không** dùng `tolerations: [{operator: Exists}]` cho tiện? Vì như vậy nó sẽ lên cả control plane và ingress node — pod privileged không cần thiết ở đó. Cái giá phải trả: khi thêm node ứng dụng có taint mới, phải nhớ thêm toleration cho node plugin (đưa vào checklist onboard node).

> Nhớ kiểm tra toleration của **mọi DaemonSet hệ thống** trước khi taint node mới. Trong trường hợp này Cilium, kube-proxy, node-exporter, fluent-bit đều tolerate tất cả, nhưng agent APM thì không — và phải quyết định riêng có cho nó lên storage node hay không.

## 6. Sizing: tính RAM trước khi tính dung lượng

Ceph dùng RAM làm cache, và **tăng RAM đúng lúc cluster yếu nhất** (recovery sau sự cố). Đặt limit quá thấp → OOM-kill OSD → thêm PG degraded → recovery dài hơn → vòng xoáy.

| Thành phần | CPU request | RAM request | RAM limit |
|-----------|------------:|------------:|----------:|
| OSD | 1000m | 4 GiB | 6 GiB |
| MON | 500m | 1 GiB | 2 GiB |
| MGR | 250m | 512 MiB | 1.5 GiB |
| crash collector / exporter / mgr-sidecar | 20m mỗi loại | 40–60 MiB | 60–128 MiB |

Nguyên tắc:

- **Không đặt CPU limit** cho daemon Ceph.
- `osd_memory_target = min(request, 0.8 × limit)` → 4 GiB, khớp mặc định Ceph, còn 2 GiB đệm trước OOM.
- Tổng **limit** mọi pod trên node (~12 GiB) < allocatable (~14.9 GiB) → không overcommit.
- **Không dùng resource mặc định của chart**: với 4 vCPU, mặc định đẩy CPU request lên ~3.4/3.6 vCPU, không còn chỗ cho OSD prepare job khi thay đĩa.
- Tắt `logCollector` của Rook (daemon log ra stdout, fluent-bit đã thu) để bỏ một sidecar trên mỗi pod.

## 7. Triển khai bằng GitOps

![Luồng triển khai Rook-Ceph bằng Argo CD, từng bước một](images/03-gitops-flow.jpg)

### 7.1 Rook v1.21 cần **ba** chart, không phải hai

Đây là điểm dễ vấp nhất nếu bạn đọc tài liệu cũ. Từ Rook v1.21, CSI được quản lý bởi **ceph-csi-operator**, và cấu hình driver nằm trong CR `OperatorConfig`/`Driver` thay vì `rook-ceph-operator-config`:

| Thứ tự | Chart | Tạo ra |
|--------|-------|--------|
| 1 | `rook-release/rook-ceph` v1.21.4 | CRD, Rook operator, ceph-csi-operator (subchart) |
| 2 | `ceph-csi-operator/ceph-csi-drivers` 1.1.1 | `OperatorConfig`, `Driver` RBD |
| 3 | `rook-release/rook-ceph-cluster` v1.21.4 | `CephCluster`, toolbox, ServiceMonitor |

Thiếu chart số 2 thì CSI không provision/mount được gì.

### 7.2 Ba cái bẫy trong giá trị mặc định

**Bẫy 1 — chart cluster tạo default StorageClass.** Giá trị mặc định của `rook-ceph-cluster` tạo pool + StorageClass `ceph-block` với `isDefault: true`, kèm CephFilesystem (MDS 4 GiB) và object store RGW, và `useAllDevices: true`. Trên một cụm đã có default StorageClass, bạn sẽ có **hai default** — PVC mới không chỉ định class sẽ rơi vào đâu là chuyện may rủi.

```yaml
# values-rook-ceph-cluster.yaml (trích)
cephBlockPools: []      # pool quản lý riêng, StorageClass tạo ở phase sau
cephFileSystems: []
cephObjectStores: []
cephClusterSpec:
  storage:
    useAllNodes: false
    useAllDevices: false
    nodes:
      - name: storage01
        devices:
          - name: "/dev/disk/by-id/wwn-0x6000c29..."   # đường dẫn ổn định, không dùng sdb
```

Luôn `helm template` rồi grep `kind: StorageClass` và `is-default-class` trước khi sync.

**Bẫy 2 — toleration của CSI node plugin bị "nuốt".** Chart `ceph-csi-drivers` luôn render `tolerations: []` trong `Driver`. Trong mã nguồn ceph-csi-operator, giá trị mặc định từ `OperatorConfig` chỉ được dùng khi trường của `Driver` là `nil`:

```go
// rút gọn từ mergeDriverSpecs
if dest.Tolerations == nil {
    dest.Tolerations = src.Tolerations
}
```

Một mảng rỗng **không phải nil** → toleration bạn khai ở `OperatorConfig` bị ghi đè, node plugin không lên được node có taint, pod ở đó kẹt `ContainerCreating`. Cách đúng là khai báo ngay ở driver:

```yaml
# values-ceph-csi-drivers.yaml (trích)
drivers:
  rbd:
    enabled: true
    name: rook-ceph.rbd.csi.ceph.com
    snapshotPolicy: volumeSnapshot
    nodePlugin:
      tolerations:
        - { key: workload, operator: Equal, value: ai, effect: NoSchedule }
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - { key: storage, operator: NotIn, values: ["ceph"] }
    controllerPlugin:
      replicas: 2
  cephfs:
    enabled: false
```

**Bẫy 3 — cùng cơ chế với số replica.** Chúng tôi đặt `controllerPlugin.replicas: 2` ở `OperatorConfig` nhưng thực tế chỉ có 1 pod: chart mặc định `drivers.rbd.controllerPlugin.replicas: 1` ghi đè. Bài học chung: **với ceph-csi-drivers 1.1.x, khai báo mọi thứ quan trọng ở cấp `drivers.<name>`**, và kiểm chứng trên CR `Driver` thật sau khi sync:

```bash
kubectl -n rook-ceph get drivers.csi.ceph.io rook-ceph.rbd.csi.ceph.com \
  -o jsonpath='{.spec.controllerPlugin.replicas} {.spec.nodePlugin.tolerations}'
```

### 7.3 Argo CD an toàn cho storage

Storage là thứ "xoá nhầm là mất". Các Application của Rook-Ceph được cấu hình:

- **AppProject riêng** chỉ cho phép đích là namespace `rook-ceph` và một số kind cấp cụm cần thiết (Namespace, CRD, ClusterRole/Binding).
- **Không automated sync** — mỗi bước sync thủ công, kiểm chứng xong mới sang bước sau.
- **Không prune**, annotation `Delete=false,Prune=false` trên CephCluster/pool.
- **Không finalizer** `resources-finalizer.argocd.argoproj.io` — xoá Application không được kéo theo CRD (xoá CRD = xoá mọi CR Ceph).
- `ServerSideApply=true` cho chart operator (CRD Rook vượt giới hạn annotation của client-side apply).
- Namespace `rook-ceph` gắn Pod Security `privileged` qua `managedNamespaceMetadata`.
- `cleanupPolicy.confirmation: ""` — **không bao giờ** đặt `yes-really-destroy-data` qua GitOps.

```yaml
# Application (trích) — multi-source: chart chính thức + values trong repo
spec:
  project: storage
  sources:
    - repoURL: https://charts.rook.io/release
      chart: rook-ceph
      targetRevision: v1.21.4
      helm:
        valueFiles:
          - $values/environments/dev/values/values-rook-ceph-operator.yaml
    - repoURL: https://github.com/<org>/<platform-repo>.git
      targetRevision: main
      ref: values
  syncPolicy:
    managedNamespaceMetadata:
      labels:
        pod-security.kubernetes.io/enforce: privileged
    syncOptions:
      - CreateNamespace=true
      - ServerSideApply=true
```

### 7.4 Cổng kiểm tra trước khi tạo OSD

Trước bước tạo CephCluster (bước duy nhất ghi xuống đĩa thật), mọi điều kiện sau phải đạt:

| Cổng | Kiểm tra |
|------|---------|
| Đĩa | Script read-only xác nhận đĩa OSD vẫn sạch, đúng by-id |
| Firewall | ufw/nftables/iptables không chặn, port Ceph (3300, 6800–7300, 9283, 9926) chưa bị chiếm |
| Node | Ready, không cordon, chỉ pod DaemonSet trên storage node |
| Git | Values đã nằm trên nhánh Argo CD đọc |
| Render | `helm template` không sinh StorageClass, image không dùng `latest` |

### 7.5 Kiểm chứng sau mỗi bước

```bash
# Sau chart operator
kubectl -n rook-ceph get deploy          # rook-ceph-operator, ceph-csi-controller-manager 1/1
kubectl get sc                           # StorageClass cũ không đổi

# Sau chart CSI drivers
kubectl -n rook-ceph get ds              # rbd nodeplugin DESIRED = số node ứng dụng
kubectl -n rook-ceph get pods -o wide | grep nodeplugin

# Sau CephCluster
TOOLS="kubectl -n rook-ceph exec deploy/rook-ceph-tools --"
$TOOLS ceph status                       # HEALTH_OK, 3 mon quorum, 3 osd up/in
$TOOLS ceph osd tree                     # 3 host, mỗi host 1 OSD
$TOOLS ceph config show osd.0 osd_memory_target   # 4294967296
```

## 8. Tổng hợp bài học

1. **Preflight read-only cứu bạn nhiều lần**: thiếu `disk.EnableUUID`, VM clone trùng SSH host key, chrony xung đột với systemd-timesyncd — tất cả lộ ra trước khi thay đổi thật.
2. **Đọc values mặc định của chart như đọc hợp đồng.** `rook-ceph-cluster` mặc định tạo default StorageClass và dùng mọi đĩa trống.
3. **Với ceph-csi-drivers 1.1.x, khai báo ở cấp `Driver`**; mảng rỗng ghi đè giá trị mặc định.
4. **Taint ngay lúc join**, đừng đợi join xong mới taint.
5. **Sizing theo kịch bản recovery**, không theo trạng thái bình thường.
6. **Nói rõ giới hạn**: một host vật lý thì không có HA vật lý; replica không phải backup.
7. **GitOps cho storage phải "chậm"**: không auto-sync, không prune, không finalizer.

## 9. Phần tiếp theo

- **StorageClass** `ceph-rbd` (Retain) và `ceph-rbd-test` (Delete), không đổi default StorageClass hiện có.
- **VolumeSnapshot**: cụm chưa có snapshot CRD và snapshot-controller — cần cài trước VolumeSnapshotClass.
- **Kiểm thử**: provisioning, expansion, snapshot/restore, fio trên PVC test, mô phỏng mất một node (chỉ khi HEALTH_OK).
- **Monitoring**: ServiceMonitor + PrometheusRule của Rook, dashboard Ceph trên Grafana sẵn có.
- **Backup và migrate từ NFS**: database dùng backup native, giữ nguyên dữ liệu NFS cho tới khi xác nhận.

## Tham khảo

- [Rook v1.21 — Ceph CSI Drivers](https://rook.io/docs/rook/v1.21/Storage-Configuration/Ceph-CSI/ceph-csi-drivers/)
- [Rook — CSI Configuration (OperatorConfig/Driver)](https://github.com/rook/rook/blob/v1.21.4/Documentation/Storage-Configuration/Ceph-CSI/csi-configuration.md)
- [Rook — Ceph-CSI Driver Helm Chart](https://github.com/rook/rook/blob/v1.21.4/Documentation/Helm-Charts/csi-drivers-chart.md)
- [ceph-csi-operator](https://github.com/ceph/ceph-csi-operator)
- [Kubernetes — Taints and Tolerations](https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/)
- [Argo CD — Sync Options](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/)
