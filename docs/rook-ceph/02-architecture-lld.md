# Phase 1 — Low-Level Design: Rook-Ceph trên cụm npd-k8s

| Mục | Giá trị |
|-----|---------|
| Trạng thái | Bản thiết kế, chờ phê duyệt |
| Đầu vào | [`01-architecture-hld.md`](./01-architecture-hld.md), [`03-resource-sizing.md`](./03-resource-sizing.md) |
| Phiên bản | Rook v1.21.4, Ceph `quay.io/ceph/ceph:v20.2.4`, ceph-csi-operator (subchart 1.1.0 của `rook-ceph` v1.21.4) |

Mọi YAML trong tài liệu này là **minh hoạ thiết kế**. Manifest thật được tạo ở Phase 5–6 và phải qua `helm template`/`kubectl --dry-run=server` với đúng version chart trước khi áp dụng. Giá trị trong `<...>` là thông tin chưa có, không được tự điền.

## 1. Storage VM

### 1.1 Thông số

| Hostname | vCPU | RAM | Reservation | OS disk | Data disk | Datastore | IP |
|----------|-----:|----:|-------------|--------:|----------:|-----------|----|
| npd-storage01 | 4 | 16 GB | 100% RAM | 40 GB | 150 GB | datastore3 | 10.100.1.131 |
| npd-storage02 | 4 | 16 GB | 100% RAM | 40 GB | 150 GB | khác 01/03 (chưa xác nhận tên) | 10.100.1.132 |
| npd-storage03 | 4 | 16 GB | 100% RAM | 40 GB | 150 GB | khác 01/02 (chưa xác nhận tên) | 10.100.1.133 |

RAM thực tế là 16 GB (phát hiện ở Phase 3, thay giả định 8 GB). Mỗi VM nằm trên một datastore khác nhau (người vận hành xác nhận); không dùng datastore2.

Tên node đã chốt: `npd-storage01..03` (theo convention `npd-*` hiện có).

### 1.2 Cấu hình VMware bắt buộc

| Thiết lập | Giá trị | Lý do |
|-----------|---------|-------|
| Data disk provisioning | **Thick provision eager zeroed** (hoặc lazy zeroed) | Thin disk có thể làm datastore đầy → mọi VM trên datastore bị pause; eager zeroed tránh penalty ghi lần đầu |
| Data disk mode | Independent – Persistent | Snapshot VMware **không** được chụp đĩa OSD (snapshot VM làm OSD bị đóng băng/phình delta file, và không nhất quán ở mức cluster) |
| Controller | VMware Paravirtual (PVSCSI); data disk nên ở controller riêng (SCSI 1) | Hàng đợi sâu hơn, tách I/O OS và OSD |
| `disk.EnableUUID = TRUE` | Bật | Để Linux thấy serial ổn định → có `/dev/disk/by-id/scsi-...`/`wwn-...` |
| Memory reservation | 100% (16 GB, "Reserve all guest memory") | Không ballooning/swap ở hypervisor, không tạo file `.vswp` trên datastore |
| Memory Hot Plug | **Tắt** | Hot-add làm sai lệch allocatable/`osd_memory_target` và tắt vNUMA; một VM đang bật → tắt trước Phase 5 |
| CPU | 4 vCPU, 1 socket; không đặt CPU limit | CPU limit gây độ trễ heartbeat OSD |
| VMware Tools | `open-vm-tools` | Theo yêu cầu |
| NIC | VMXNET3, cùng port group với node K8s hiện có | Cùng L2 `10.100.1.0/24` |

### 1.3 Nhận diện data disk

Không giả định tên `/dev/sdb`. Ở Phase 3, script read-only thu thập trên từng node:

```bash
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS,MODEL,SERIAL,ROTA
ls -l /dev/disk/by-id/ /dev/disk/by-path/
blkid; findmnt; pvs; vgs; lvs; wipefs -n /dev/<candidate>
```

Tiêu chí chấp nhận một device làm OSD:

1. Kích thước ≈ 150 GB và **khác** OS disk (40 GB).
2. Không partition, không FSTYPE, không mount, không PV/VG/LV, `wipefs -n` trống.
3. Có symlink ổn định trong `/dev/disk/by-id/` (ưu tiên `wwn-*`, sau đó `scsi-*`); nếu không có (thiếu `disk.EnableUUID`), dùng `/dev/disk/by-path/pci-...` và ghi rõ rủi ro.

Bất kỳ tiêu chí nào sai → **dừng**, không wipe tự động, báo người vận hành.

## 2. Hệ điều hành và Kubernetes trên storage node

| Hạng mục | Giá trị | Nguồn đối chiếu |
|----------|---------|-----------------|
| OS | Ubuntu 24.04.5 LTS, kernel 6.8.0-x (cùng dòng với node hiện có) | Node hiện có |
| containerd | 2.2.1, `SystemdCgroup = true` | Node hiện có |
| kubeadm / kubelet / kubectl | **1.34.12**, `apt-mark hold` | API server v1.34.12 |
| Swap | Tắt (`failSwapOn: true` như node hiện có) | kubelet configz |
| Kernel module | `rbd`, `ceph`, `overlay`, `br_netfilter` (nạp khi boot) | Rook prerequisites |
| Gói | `lvm2`, `udev` (chạy), `chrony` (ban đầu dùng `systemd-timesyncd` như node hiện có; 2026-12-19 Ceph báo `MON_CLOCK_SKEW` 56–72 ms nên storage node chuyển sang chrony qua `playbooks/time-sync.yml`; node ứng dụng giữ timesyncd. 2026-12-20: ESXi không có NTP và nhanh ~7 h, VMware Tools đặt lại giờ VM theo host khi power on/reconfigure → chrony đổi sang `makestep 1.0 -1` để step mọi lúc khi lệch > 1 s), `open-vm-tools`, `nfs-common` (để `csi-nfs-node` hoạt động) | Rook prerequisites |
| sysctl | `net.ipv4.ip_forward=1`, `net.bridge.bridge-nf-call-iptables=1`, `fs.aio-max-nr=1048576`, `vm.swappiness=1`, `kernel.pid_max=4194304` | K8s + khuyến nghị Ceph |
| Giới hạn file | containerd unit không đặt `LimitNOFILE` quá thấp (kiểm tra `systemctl show containerd -p LimitNOFILE`) | Rook prerequisites |
| kubelet reservation (chỉ storage node) | `systemReserved: memory=256Mi,cpu=200m`, `kubeReserved: memory=256Mi,cpu=200m`, `evictionHard: memory.available=200Mi,...` | Node hiện có không có reservation; storage node cần bảo vệ OS khỏi OSD/MON |
| Join | `kubeadm token create --print-join-command` tạo tại chỗ trên `npd-master`, truyền qua biến `no_log`, token TTL ngắn; không ghi file/log | Yêu cầu bảo mật |

## 3. Label, taint và lập lịch

### 3.1 Label/taint

| Loại | Key | Value | Effect |
|------|-----|-------|--------|
| Label | `node-role.kubernetes.io/storage` | `true` | — |
| Label | `storage` | `ceph` | — |
| Label | `workload` | `storage` | — |
| Taint | `dedicated` | `storage` | `NoSchedule` |

`node-role.kubernetes.io/*` không thể tự gắn qua `kubelet --node-labels` (NodeRestriction) → gắn bằng `kubectl label` sau khi join. Taint được đặt **ngay lúc join** (`kubeadm join --config` với `nodeRegistration.taints`) để không pod ứng dụng nào kịp lập lịch lên node mới. Không thay đổi label/taint của node hiện có.

Lưu ý: key `workload` đang được dùng làm **taint** trên `npd-worker05` (`workload=ai:NoSchedule`). Dùng `workload=storage` làm **label** không xung đột kỹ thuật, nhưng tài liệu vận hành cần phân biệt.

### 3.2 Ma trận đặt pod

| Thành phần | Storage node? | Cơ chế |
|-----------|---------------|--------|
| MON, MGR, OSD, MDS, crash collector, ceph-exporter, OSD prepare job | **Bắt buộc** | `nodeAffinity` required `storage=ceph` + toleration `dedicated=storage:NoSchedule` (`placement.all` của CephCluster) |
| Rook operator, ceph-csi-operator | Không | Không toleration → tự rơi vào worker ứng dụng |
| CSI controller (provisioner RBD/CephFS) | Không | 2 replica, anti-affinity giữa replica, trên worker ứng dụng |
| CSI node plugin (RBD/CephFS) | **Không** | Toleration **cụ thể** `workload=ai:NoSchedule` (chỉ thêm worker05; không dùng `Exists` để tránh lên master/route), kèm nodeAffinity `storage NotIn [ceph]`. Phải khai báo ở `drivers.rbd.nodePlugin` của chart `ceph-csi-drivers` — xem `04-node-scheduling.md` mục 5.2 |
| Toolbox, snapshot-controller | Không | Worker ứng dụng |
| Cilium, cilium-envoy, kube-proxy, csi-nfs-node, node-exporter, fluent-bit | Có | Toleration `operator: Exists` — đã xác minh ở Phase 4 |
| MDS (khi bật CephFS) | **Bắt buộc** | `placement.all` của CephCluster **không** áp cho MDS → khai báo trong `CephFilesystem.spec.metadataServer.placement` |
| Instana agent | **Có** (đã chốt 2026-12-19) | Thêm toleration `dedicated=storage:NoSchedule` qua Helm overlay — `04-node-scheduling.md` mục 7 |
| Ứng dụng | **Không** | Taint |

### 3.3 Anti-affinity và phân bố

- MON: `count: 3`, `allowMultiplePerNode: false` → mỗi storage node đúng 1 MON.
- MGR: `count: 2`, `allowMultiplePerNode: false` → 2 node khác nhau; module `rook` tắt, sidecar `mgr-sidecar` cập nhật service về MGR active.
- OSD: mỗi node 1 OSD do khai báo device theo node.
- MDS: `activeCount: 1`, `activeStandby: false` (standby nguội, tiết kiệm RAM), Rook tự đặt anti-affinity giữa các MDS; thêm `preferredDuringScheduling` tránh node đang có MGR khi có thể.
- PodDisruptionBudget do Rook quản lý (`disruptionManagement.managePodBudgets: true`): chỉ cho drain 1 failure domain (host) một lúc.
- PriorityClass: MON/OSD `system-node-critical`, MGR/MDS `system-cluster-critical`.

## 4. Mạng

**Đã chốt host network** (2026-12-19). Firewall host cho các port dưới đây được làm ở Phase 5, trước khi tạo CephCluster.

### 4.1 Lựa chọn

| Tiêu chí | Host network (đề xuất) | Pod network (Cilium VXLAN) |
|----------|------------------------|-----------------------------|
| Overhead | Không đóng gói, MTU 1500 | VXLAN, MTU thực ~1450, tốn CPU |
| Phụ thuộc Cilium 1.16 | Không (data path) | Có |
| Địa chỉ MON | IP node, cố định | ClusterIP/pod IP |
| NetworkPolicy K8s | Không áp dụng → cần firewall host | Áp dụng được |
| Cổng lộ trên LAN | Có (cần firewall) | Không |
| Đổi sau khi tạo cluster | **Không được** | **Không được** |

### 4.2 Cấu hình (minh hoạ)

```yaml
network:
  provider: host
  connections:
    requireMsgr2: true      # mặc định Rook 1.21; kernel 6.8 hỗ trợ msgr2 (>= 5.11)
    encryption:
      enabled: false        # bật sau nếu cần, tốn CPU
    compression:
      enabled: false
```

### 4.3 Cổng và firewall host (storage node)

| Cổng | Giao thức | Dịch vụ | Nguồn được phép |
|------|-----------|---------|-----------------|
| 3300 | TCP | MON msgr2 | Tất cả node K8s (client kernel RBD/CephFS, CSI) + storage node |
| 6800–7300 | TCP | OSD, MGR, MDS | Tất cả node K8s + storage node |
| 9283 | TCP | MGR Prometheus | Node K8s + dải pod Cilium (Prometheus) |
| 9926 | TCP | ceph-exporter | Node K8s + dải pod Cilium |
| 7000/8443 | TCP | Dashboard | Chỉ qua port-forward (dải pod/node) |
| 6789 | TCP | MON msgr1 | **Đóng** (requireMsgr2) |
| 22, 10250, 4240, 8472/UDP, 4244, 9100, 9962–9965 | | SSH, kubelet, Cilium health/VXLAN/Hubble, node-exporter, Cilium metrics | Giữ như node hiện có |

Firewall host là thay đổi rủi ro (dễ chặn nhầm Cilium/kubelet). Kế hoạch: Phase 5 chỉ **audit** read-only (`infrastructure/ansible/storage-nodes/playbooks/audit-firewall.yml`: trạng thái ufw/nftables/iptables, port Ceph trống trước khi tạo cluster, MON 3300 reachable từ worker sau khi tạo); bật chặn là thay đổi riêng, sau khi Ceph ổn định và đã xác nhận danh sách nguồn thực tế. Các port chỉ lộ trong LAN 10.100.1.0/24, không ra Internet. Nguồn pod dùng dải Cilium thực tế (`10.0.0.0/8` theo `cluster-pool-ipv4-cidr`).

## 5. CephCluster (minh hoạ)

```yaml
apiVersion: ceph.rook.io/v1
kind: CephCluster
metadata:
  name: rook-ceph
  namespace: rook-ceph
  annotations:
    argocd.argoproj.io/sync-options: Delete=false,Prune=false
spec:
  cephVersion:
    image: quay.io/ceph/ceph:v20.2.4
    allowUnsupported: false
  dataDirHostPath: /var/lib/rook
  skipUpgradeChecks: false
  continueUpgradeAfterChecksEvenIfNotHealthy: false
  mon:
    count: 3
    allowMultiplePerNode: false
  mgr:
    count: 2
    allowMultiplePerNode: false
    modules:
      - name: pg_autoscaler
        enabled: true
  dashboard:
    enabled: true
    ssl: true
  monitoring:
    enabled: true
  network: { provider: host, connections: { requireMsgr2: true } }
  crashCollector:
    disable: false
  logCollector:
    enabled: false               # log ra stdout → fluent-bit hiện có thu thập; tiết kiệm RAM
  cleanupPolicy:
    confirmation: ""             # KHÔNG BAO GIỜ đặt yes-really-destroy-data qua GitOps
    allowUninstallWithVolumes: false
  removeOSDsIfOutAndSafeToRemove: false
  disruptionManagement:
    managePodBudgets: true
    osdMaintenanceTimeout: 30
  priorityClassNames:
    mon: system-node-critical
    osd: system-node-critical
    mgr: system-cluster-critical
  cephConfig:
    global:
      osd_pool_default_size: "3"
      osd_pool_default_min_size: "2"
    mon:
      mon_memory_target: "1073741824"      # 1 GiB, dưới limit MON 2 GiB
    osd:
      osd_mclock_profile: high_client_ops  # ưu tiên I/O ứng dụng khi recovery
  placement:
    all:
      nodeAffinity:
        requiredDuringSchedulingIgnoredDuringExecution:
          nodeSelectorTerms:
            - matchExpressions:
                - { key: storage, operator: In, values: ["ceph"] }
      tolerations:
        - { key: dedicated, operator: Equal, value: storage, effect: NoSchedule }
  resources: {}                  # xem 03-resource-sizing.md mục 3
  storage:
    useAllNodes: false
    useAllDevices: false
    nodes:
      - name: npd-storage01
        devices:
          - name: "/dev/disk/by-id/wwn-0x6000c298e4bd9bf121cea19e811a10df"
      - name: npd-storage02
        devices:
          - name: "/dev/disk/by-id/wwn-0x6000c29a4fca010bcc1d5d846b91fcd9"
      - name: npd-storage03
        devices:
          - name: "/dev/disk/by-id/wwn-0x6000c29ba4d58a9ab77af8451094de65"
```

Cú pháp `devices[].name` nhận đường dẫn udev đầy đủ như `/dev/disk/by-id/...` đã được xác minh trong tài liệu CRD Rook v1.21. `deviceClass` để Ceph tự nhận (VMDK thường báo `ROTA=1` → `hdd`); chỉ đặt `deviceClass: ssd` tường minh khi `esxcli` xác nhận datastore là SSD, vì device class ảnh hưởng tham số BlueStore/mClock.

## 6. Pool và filesystem

### 6.1 Thiết kế

| Pool | Loại | size / min_size | Failure domain | `target_size_ratio` | Dùng cho |
|------|------|-----------------|----------------|--------------------:|----------|
| `.mgr` (CephBlockPool `builtin-mgr`) | replicated | 3 / 2 | host | — | Nội bộ MGR |
| `ceph-rbd-pool` | replicated | 3 / 2 | host | 0.75 | StorageClass `ceph-rbd`, `ceph-rbd-test` |
| `cephfs-metadata` | replicated | 3 / 2 | host | — (nhỏ) | Metadata CephFS |
| `cephfs-data0` | replicated | 3 / 2 | host | 0.20 | StorageClass `ceph-filesystem` |

- `min_size 2`: với size 3, Ceph mặc định min_size 2 — cho phép tiếp tục ghi khi mất 1 host nhưng không ghi khi chỉ còn 1 bản (tránh mất dữ liệu khi bản cuối hỏng). Không hạ xuống 1.
- `requireSafeReplicaSize: true` để Rook từ chối size 1.
- PG: `pg_autoscaler` bật; với 3 OSD và `mon_target_pg_per_osd` mặc định 100, tổng ~100 PG được phân theo `target_size_ratio`. Không đặt `pg_num` cứng.
- Không nén, không erasure coding (cần ≥ 4–5 host mới có ý nghĩa).
- Chống xoá nhầm: `CephFilesystem.preserveFilesystemOnDelete: true`; với `CephBlockPool`, xoá CR sẽ xoá pool nhưng Rook từ chối khi pool còn RBD image (hành vi này cần kiểm chứng trên v1.21.4 bằng cluster test ở Phase 7). Lớp bảo vệ chính là annotation Argo `Delete=false,Prune=false` và RBAC: chỉ cluster-admin được xoá CR `ceph.rook.io`.

### 6.2 CephFilesystem (minh hoạ)

```yaml
apiVersion: ceph.rook.io/v1
kind: CephFilesystem
metadata:
  name: cephfs
  namespace: rook-ceph
spec:
  metadataPool:
    replicated: { size: 3, requireSafeReplicaSize: true }
  dataPools:
    - name: data0
      failureDomain: host
      replicated: { size: 3, requireSafeReplicaSize: true }
      parameters: { target_size_ratio: "0.2" }
  preserveFilesystemOnDelete: true
  metadataServer:
    activeCount: 1
    activeStandby: false
    priorityClassName: system-cluster-critical
    resources: {}               # xem sizing
    placement: {}               # giống placement.all của CephCluster
```

**Đã chốt hoãn CephFS** (2026-12-19): Phase 5–6 chỉ tạo pool RBD và `ceph-rbd`/`ceph-rbd-test`; `CephFilesystem`, pool `cephfs-*`, `ceph-filesystem` và MDS được triển khai khi có workload RWX cụ thể. Thiết kế dưới đây giữ nguyên cho giai đoạn đó.

## 7. CSI và StorageClass

### 7.1 CSI

- Rook v1.21 cài **ceph-csi-operator** (subchart 1.1.0 trong chart `rook-ceph`), nhưng **không** tự tạo driver. Driver được khai báo qua CR `OperatorConfig` + `Driver` bằng chart riêng `ceph-csi-operator/ceph-csi-drivers` (1.1.1, values khuyến nghị của Rook v1.21.4). Replica controller, toleration node plugin, `kubeletDirPath`, `snapshotPolicy` đều nằm trong chart này (đã xác minh ở Phase 4, `04-node-scheduling.md` mục 5).
- Chỉ bật driver RBD (`drivers.cephfs.enabled: false` cho tới khi bật CephFS); `snapshotPolicy: volumeSnapshot` để có sidecar snapshotter.
- Mounter: kernel `krbd` cho RBD, kernel client cho CephFS (kernel 6.8). Không dùng `rbd-nbd`/`ceph-fuse` (restart CSI pod làm rớt mount).
- `kubeletDir: /var/lib/kubelet` (khớp csi-driver-nfs hiện có).
- Snapshot sidecar chỉ hoạt động khi đã có CRD `snapshot.storage.k8s.io` + snapshot-controller. Phase 4 xác nhận cụm **chưa có** cả hai → cài ở Phase 6 trước VolumeSnapshotClass.

### 7.2 StorageClass (thiết kế cho Phase 6)

| Tên | Provisioner | Pool | Access | Reclaim | Expansion | Binding | Default |
|-----|-------------|------|--------|---------|-----------|---------|---------|
| `ceph-rbd` | `rook-ceph.rbd.csi.ceph.com` | `ceph-rbd-pool` | RWO (Block/Filesystem ext4) | **Retain** | true | Immediate | **không** |
| `ceph-filesystem` | `rook-ceph.cephfs.csi.ceph.com` | `cephfs-data0` | RWX | **Retain** | true | Immediate | không |
| `ceph-rbd-test` | `rook-ceph.rbd.csi.ceph.com` | `ceph-rbd-pool` | RWO | **Delete** | true | Immediate | không |

RBD `imageFeatures: layering,exclusive-lock,object-map,fast-diff,deep-flatten` (kernel ≥ 5.4). Tên provisioner phụ thuộc prefix của ceph-csi-operator — xác minh ở Phase 5.

VolumeSnapshotClass: `ceph-rbd-snapclass` (`Retain`) và `ceph-rbd-snapclass-test` (`Delete`); `ceph-filesystem-snapclass` khi bật CephFS. Snapshot CRD + snapshot-controller: external-snapshotter v8.6.0 (khớp sidecar `csi-snapshotter`), ns riêng `snapshot-controller`. Runbook: `07-storageclass-snapshot.md`.

`nfs-csi` không đổi, vẫn là default.

## 8. Bảo mật

- Namespace `rook-ceph`: label `pod-security.kubernetes.io/enforce=privileged` (cùng audit/warn).
- AppProject mới `storage`:
  - `sourceRepos`: repo Git `cloud-native-platform`, `https://charts.rook.io/release`, `https://ceph.github.io/ceph-csi-operator`. external-snapshotter được kéo qua kustomize remote base trong repo platform, không cần thêm sourceRepo.
  - `destinations`: `rook-ceph`, `snapshot-controller` (từ Phase 6; cố ý không dùng `kube-system`).
  - `clusterResourceWhitelist`: Namespace, CustomResourceDefinition, ClusterRole/Binding, StorageClass, VolumeSnapshotClass. CSIDriver do ceph-csi-operator tạo, không qua Argo CD; snapshot v8 không còn validation webhook.
- Không có secret nào trong Git: keyring, secret CSI do Rook sinh trong cụm.
- Dashboard: `ssl: true`, đổi mật khẩu admin sau cài đặt. Truy cập nội bộ `https://npd-ceph.co` (f5-lb `46-npd-ceph.conf` → HAProxy Ingress `haproxy.org/server-ssl` → mgr active); không qua Cloudflare Tunnel/VIP public. Dự phòng: `kubectl -n rook-ceph port-forward svc/rook-ceph-mgr-dashboard 8443:8443`.
- Toolbox: chỉ cluster-admin; có thể scale về 0 khi không dùng.
- Firewall host theo mục 4.3.

## 9. Monitoring (thiết kế cho Phase 8)

| Nguồn | Cách thu thập |
|-------|---------------|
| MGR module prometheus (`:9283`) | ServiceMonitor `rook-ceph-mgr` (Rook tạo khi `monitoring.enabled`) |
| ceph-exporter (`:9926`, hiệu năng theo daemon) | ServiceMonitor `rook-ceph-exporter` |
| CSI (provisioner, node plugin) | ServiceMonitor/PodMonitor nếu operator expose; bổ sung alert PVC `Pending` qua kube-state-metrics |
| Node storage (CPU, RAM, disk latency) | node-exporter hiện có |
| PVC usage | kubelet `kubelet_volume_stats_*` (RBD báo đúng theo volume, khác NFS) |

Alert (bổ sung PrometheusRule của Rook): health ERR/WARN, OSD down, MON quorum < 3, MGR không active, PG degraded/undersized/inactive, raw usage 70/80/85%, pool near quota, OSD commit/apply latency cao, recovery kéo dài, PVC Pending > 5 phút với StorageClass Ceph, OOMKilled daemon Ceph, RAM storage node > 85%.

Dashboard Grafana: bộ dashboard chính thức của Ceph (ceph-mixin: cluster, OSD, pool, RBD, CephFS) nạp qua ConfigMap với label sidecar Grafana hiện có.

Triển khai thực tế (Phase 8, chi tiết `09-monitoring.md`): rule chuẩn từ chart Rook (`createPrometheusRules: true`, `CephOSDDownHigh` thêm `for: 3m`, tắt nhóm `nodes`); 11 alert riêng `npd-ceph-alerts` (ngưỡng OSD 70/80%, mất đồng bộ NTP, PVC Pending, CSI, OOM, pod lạ, RAM/disk storage node); 5 dashboard ceph-mixin v20.2.4 (cluster-advanced, OSD ×2, pool ×2 — bỏ host dashboard và RBD/CephFS) qua Application `storage-rook-ceph-monitoring`.

## 10. GitOps (thiết kế cho Phase 9)

```text
environments/dev-k8s/
├── storage-appproject.yaml                       # AppProject "storage"
├── argocd/applications/storage-app-of-apps.yaml  # Phase 9; Phase 5 apply từng Application riêng lẻ
└── argocd/applications/storage/
    ├── 00-snapshot-controller.yaml   wave -10   CRD + controller
    ├── 10-rook-ceph-operator.yaml    wave -5    chart rook-ceph (CRD + operator + ceph-csi-operator)
    ├── 15-ceph-csi-drivers.yaml      wave -3    chart ceph-csi-drivers (OperatorConfig + Driver RBD)
    ├── 20-rook-ceph-cluster.yaml     wave 0     CephCluster (chart rook-ceph-cluster hoặc manifest)
    ├── 30-rook-ceph-pools.yaml       wave 5     CephBlockPool, CephFilesystem
    ├── 40-rook-ceph-storageclasses.yaml wave 10 StorageClass + VolumeSnapshotClass
    └── 50-rook-ceph-monitoring.yaml  wave 15    PrometheusRule bổ sung, dashboard
```

Health check tùy chỉnh trong `argocd-cm` (để wave sau chỉ chạy khi CephCluster thật sự sẵn sàng):

```lua
-- resource.customizations.health.ceph.rook.io_CephCluster
hs = { status = "Progressing", message = "Waiting for CephCluster" }
if obj.status ~= nil and obj.status.phase ~= nil then
  local health = obj.status.ceph and obj.status.ceph.health or ""
  if obj.status.phase == "Ready" and (health == "HEALTH_OK" or health == "HEALTH_WARN") then
    hs.status = "Healthy"
  elseif obj.status.phase == "Failure" or health == "HEALTH_ERR" then
    hs.status = "Degraded"
  end
  hs.message = obj.status.phase .. " " .. health
end
return hs
```

Tương tự cho `CephBlockPool`, `CephFilesystem` (`status.phase == "Ready"`). `HEALTH_WARN` được coi là Healthy để không chặn sync vì cảnh báo nhỏ (ví dụ clock skew) — nhưng vẫn có alert Prometheus.

**Quyết định 2026-12-19: không làm.** Người dùng không gom Ceph vào app-of-apps; 7 Application `storage-*` tiếp tục apply tay từ `argocd/applications/storage/`, sync tay. Không thêm Lua vào `argocd-cm` (Argo CD v3.5.3 đã có sẵn health check `CephCluster`). Phase 9 chuyển thành migrate dữ liệu NFS → Ceph.

Chặn xoá: `prune: false` trên mọi Application storage; annotation `Delete=false,Prune=false` trên CephCluster/pool/filesystem/StorageClass; Application **không** gắn finalizer `resources-finalizer.argocd.argoproj.io`. Thao tác xoá chỉ làm thủ công theo runbook có phê duyệt.

Lưu ý: root `argocd/app-of-apps.yaml` include `*-app-of-apps.yaml`; nếu sau này apply root, `storage-app-of-apps.yaml` sẽ được nhận tự động — chấp nhận được vì app-of-apps storage không bật automated.

## 11. Vận hành

| Tác vụ | Quy trình tóm tắt |
|--------|------------------|
| Bảo trì 1 storage node | Kiểm tra HEALTH_OK → `ceph osd set noout` → `kubectl drain <node> --ignore-daemonsets --delete-emptydir-data` → bảo trì → uncordon → chờ HEALTH_OK → `ceph osd unset noout`. **Không bao giờ 2 node cùng lúc** |
| Reboot ESXi | Dừng ứng dụng dùng Ceph → `noout` → tắt lần lượt storage VM → sau khi bật lại chờ 3 MON quorum + OSD up → `unset noout` |
| Nâng Rook | Từng minor một, operator trước cluster sau, chỉ khi HEALTH_OK |
| Nâng Ceph | Theo bảng hỗ trợ của Rook, đổi image pin, chỉ khi HEALTH_OK |
| Thêm dung lượng | Thêm VMDK mới → xác minh read-only → thêm vào `nodes[].devices` qua Git |

## 12. Rollback theo phase (tổng quan)

| Phase | Rollback | Không làm |
|-------|----------|-----------|
| 3 Bootstrap | `kubectl drain` + `kubectl delete node <storage-node>`; trên **chính storage node** có thể `kubeadm reset` | Không `kubeadm reset` node hiện có |
| 4 Label/taint | `kubectl label/taint ... -` trên storage node | Không đổi node hiện có |
| 5 Rook | Xoá theo thứ tự ngược (StorageClass → pool → CephCluster → operator) chỉ khi chưa có PVC; dữ liệu trên đĩa giữ nguyên vì không có cleanupPolicy | Không đặt `yes-really-destroy-data`, không wipe đĩa tự động |
| 6 StorageClass | Xoá StorageClass mới (PV đã tạo vẫn tồn tại, `Retain`) | Không động vào `nfs-csi` |
| 9 GitOps | Tắt automated, xoá Application với `--cascade=false` | Không xoá Application có finalizer |

## 13. Cần xác nhận

1. Host network cho Ceph (mục 4).
2. Tên node và IP.
3. CephFS triển khai ngay hay hoãn.
4. Có đặt `deviceClass: ssd` không (phụ thuộc `esxcli`).
5. Firewall host: đồng ý lộ trình audit trước, chặn sau.
