# 05 — Chuẩn bị và join storage node (Phase 3)

> Phạm vi: đưa 3 VM `npd-storage01..03` vào cụm `npd-k8s` thành worker chuyên cho Ceph.
> Chưa cài Rook, chưa đụng tới data disk. Code nằm ở
> `cloud-native-platform/infrastructure/ansible/storage-nodes/`.

## 1. Tóm tắt

| Playbook | Làm gì | Ghi gì lên đâu |
|----------|--------|----------------|
| `discover-reference.yml` | Đọc version containerd/kubeadm, cấu hình containerd, CA Harbor từ `npd-worker01` | **Chỉ đọc** trên worker01; file tải về máy điều khiển (`inventories/storage/reference/`, đã git-ignore) |
| `preflight.yml` | Kiểm tra OS, CPU/RAM, kernel module, kết nối API server, trùng tên node, thời gian, **data disk** | **Chỉ đọc** (script kiểm tra disk được Ansible đẩy tạm, chạy rồi xoá) |
| `bootstrap-storage.yml` | Hostname, DNS/NTP, tắt swap, module/sysctl, containerd, kubeadm/kubelet/kubectl 1.34.12 (hold), lvm2/udev | Chỉ 3 storage VM; **không join** |
| `join-cluster.yml` | Tạo token 15 phút trên `npd-master`, join **từng node một** kèm taint, gắn label role, thu hồi token | Storage VM + 1 bootstrap token + label trên node mới |
| `validate-storage.yml` | Kiểm tra sau join (tiêu chí nghiệm thu) | **Chỉ đọc** |
| `audit-firewall.yml` | Trạng thái ufw/nftables/iptables, port Ceph trống (`--tags pre`), MON 3300 reachable (`--tags post`) — Phase 5 | **Chỉ đọc** |

Không playbook nào chạy `wipefs -a`, `sgdisk --zap-all`, `dd`, `mkfs`, `pvcreate`, `kubeadm reset`, hay sửa node hiện có.

## 2. Tại sao làm như vậy

- **Copy cấu hình từ node đang chạy, không đoán.** Repo không ghi lại containerd 2.2.1 được cài từ đâu (Docker repo hay binary). Lấy đúng gói/version/config từ `npd-worker01` để node mới giống hệt node cũ, tránh lỗi khác cgroup driver hoặc không tin cert Harbor.
- **Taint đặt ngay lúc join** (`JoinConfiguration.nodeRegistration.taints`). Nếu gắn taint sau, scheduler có thể đặt pod ứng dụng lên node mới trong vài giây đó.
- **`node-role.kubernetes.io/storage` gắn bằng kubectl** vì kubelet bị NodeRestriction chặn tự gắn label `node-role.kubernetes.io/*`. Hai label `storage=ceph`, `workload=storage` được kubelet tự gắn khi đăng ký.
- **Reserve tài nguyên cho OS** (`systemReserved`/`kubeReserved` 256Mi + 200m mỗi loại, eviction 200Mi) qua kubeadm patch `kubeletconfiguration` — chỉ áp lên node mới, không sửa ConfigMap `kubelet-config` dùng chung. Lý do: Ceph OSD/MON cần biết chắc lượng RAM thật sự còn lại (xem `03-resource-sizing.md`).
- **Token không bao giờ nằm trong Git/log.** Token được tạo lúc chạy, TTL 15 phút, các task liên quan đều `no_log`, file JoinConfiguration (mode 0600) bị xoá ngay sau join và token bị `kubeadm token delete`.
- **Kiểm tra disk chỉ đọc, dừng khi nghi ngờ.** Script `files/validate-disks.sh` chỉ dùng `lsblk`, `blkid -p`, `findmnt`, `pvs/vgs/lvs`, `wipefs -n`. Disk chỉ được nhận nếu: không phải disk OS, dung lượng 150 GB ± 5, không partition, không filesystem, không signature, không là LVM PV, không mount, không holder, có đường dẫn ổn định `/dev/disk/by-id`. Có 0 hoặc >1 disk hợp lệ → **dừng**, không tự wipe.

## 3. Yêu cầu trước khi chạy

### 3.1 VM (tạo thủ công trên ESXi — Phase 2 không dùng Terraform)

| Mục | Giá trị |
|-----|---------|
| Tên VM / hostname | `npd-storage01` (datastore1), `npd-storage02` (datastore3), `npd-storage03` (datastore4) |
| CPU / RAM | 4 vCPU, 16 GB (thực tế), **reserve 100% RAM**, tắt Memory Hot Plug, không đặt CPU limit |
| Disk 1 (OS) | 40 GB, cùng datastore với VM |
| Disk 2 (Ceph) | 150 GB, **Thick Provision Eager Zeroed**, cùng datastore, **controller PVSCSI riêng** (SCSI 1:0), mode **Independent – Persistent** |
| Advanced setting | `disk.EnableUUID = TRUE` (bắt buộc, để có `/dev/disk/by-id`) |
| NIC | VMXNET3, cùng port group với các node K8s hiện có |
| OS | Ubuntu 24.04.x server, `open-vm-tools`, OpenSSH, user có sudo bằng SSH key |
| Disk 2 | **Để trống hoàn toàn**: không partition, không format, không đưa vào LVM khi cài Ubuntu |
| Không dùng | datastore2; không snapshot VM khi Ceph đã chạy (snapshot VMware làm chậm và không nhất quán với Ceph) |

### 3.2 Máy điều khiển Ansible

Máy điều khiển: **`F5-LB` (10.100.1.100)**, user `sysadmin`, SSH key tới 3 storage VM, `npd-master`, `npd-worker01`. Máy Windows không có Ansible/WSL. Cài đặt:

```bash
python3 -m pip install --user "ansible-core>=2.16,<2.19"
cd cloud-native-platform/infrastructure/ansible/storage-nodes
ansible-galaxy collection install -r requirements.yml -p ./collections
```

SSH key tới 3 storage VM, `npd-master` (cần `sudo` để đọc `/etc/kubernetes/admin.conf`) và `npd-worker01` (chỉ đọc).

### 3.3 Thông tin cần điền

`inventories/storage/hosts.yml` (copy từ `hosts.yml.example`): IP 3 VM, SSH user.
`inventories/storage/group_vars/all.yml`: `k8s_package_version`, `containerd_package`, `containerd_package_version` (lấy từ bước 4.1), `dns_servers`, `ntp_servers`, `extra_hosts_entries` (nếu `npd-harbor.co` được phân giải qua `/etc/hosts`).

### 3.4 VM clone từ template: sinh lại danh tính máy

VM clone giữ nguyên `/etc/machine-id` và SSH host key của template. Kubelet báo `machine-id` lên Kubernetes (`nodeInfo.machineID`); trùng giữa các node gây lỗi nhận diện node, journald và DHCP. `preflight.yml` sẽ **dừng** nếu `machine-id`/`product_uuid` của storage node trùng nhau hoặc trùng node hiện có, và cảnh báo nếu SSH host key trùng.

Cách sửa — **chỉ chạy trên VM storage mới**, không chạy trên node đang có:

```bash
sudo rm -f /etc/machine-id /var/lib/dbus/machine-id
sudo systemd-machine-id-setup
sudo ln -sf /etc/machine-id /var/lib/dbus/machine-id
sudo rm -f /etc/ssh/ssh_host_*
sudo dpkg-reconfigure openssh-server
sudo reboot
```

Sau đó trên máy Ansible xoá host key cũ: `ssh-keygen -R 10.100.1.13X; ssh-keygen -R npd-storage0X`, rồi SSH lại để chấp nhận key mới.

## 4. Quy trình (mỗi bước cần phê duyệt trước khi chạy)

```bash
cd cloud-native-platform/infrastructure/ansible/storage-nodes

# 4.1 Đọc cấu hình node hiện có (chỉ đọc)
ansible-playbook playbooks/discover-reference.yml
#   -> điền version vào group_vars/all.yml

# 4.2 Preflight (chỉ đọc) — ghi lại by-id disk của từng node vào hosts.yml (ceph_osd_device)
ansible-playbook playbooks/preflight.yml

# 4.3 Bootstrap: dry-run trước, sau đó 1 node, rồi các node còn lại
ansible-playbook playbooks/bootstrap-storage.yml --check --diff
ansible-playbook playbooks/bootstrap-storage.yml --limit npd-storage01
ansible-playbook playbooks/bootstrap-storage.yml

# 4.4 Join từng node, kiểm tra xong mới join node tiếp theo
ansible-playbook playbooks/join-cluster.yml --limit npd-storage01
ansible-playbook playbooks/validate-storage.yml --limit npd-storage01
# ... lặp lại cho npd-storage02, npd-storage03

# 4.5 Nghiệm thu toàn bộ
ansible-playbook playbooks/validate-storage.yml
```

Giới hạn của `--check`: các bước cần kết quả thật (nạp module, sysctl bridge, `kubeadm version`, join) không chạy được ở check mode nên được bỏ qua hoặc báo "changed"; đây là hành vi đúng, không phải lỗi.

## 5. Tiêu chí nghiệm thu (Phase 3)

| # | Tiêu chí | Kiểm bằng |
|---|----------|-----------|
| 1 | Mỗi storage node có đúng 1 data disk sạch, nhận diện bằng `/dev/disk/by-id` | `preflight.yml`, `validate-storage.yml` |
| 2 | 3 node `Ready`, kubelet `v1.34.12` | `validate-storage.yml` |
| 3 | Label `node-role.kubernetes.io/storage=true`, `storage=ceph`, `workload=storage` | `validate-storage.yml` |
| 4 | Taint `dedicated=storage:NoSchedule` | `validate-storage.yml` |
| 5 | Chỉ pod DaemonSet chạy trên storage node (không có pod ứng dụng) | `validate-storage.yml` |
| 6 | Cilium agent `Running`, `cilium-dbg status --brief` OK | `validate-storage.yml` |
| 7 | Swap off, module `rbd/ceph/overlay/br_netfilter` đã nạp, reservation kubelet có hiệu lực, gói được hold | `validate-storage.yml` |
| 8 | Không có thay đổi nào trên node hiện có (`kubectl get nodes` các node cũ giữ nguyên label/taint) | so sánh thủ công với `00-current-state-assessment.md` mục 3.2 |

Kiểm tra thêm bằng tay (ngoài Ansible):

```bash
kubectl get nodes -L storage,workload,node-role.kubernetes.io/storage
kubectl get pods -A -o wide --field-selector spec.nodeName=npd-storage01
kubectl -n kube-system get ds   # DESIRED tăng đúng 3 với các DaemonSet chịu mọi taint
```

## 6. Ảnh hưởng tới cụm hiện có

- Các DaemonSet có toleration `Exists` (cilium, cilium-envoy, kube-proxy, csi-nfs-node, node-exporter, fluent-bit) sẽ tự chạy thêm 1 pod trên mỗi storage node — dự kiến ~0.4 GiB RAM/node. Đây là thay đổi duy nhất "lan ra" cụm.
- `instana-agent` không có toleration nên **không** chạy trên storage node (mục 13.8 trong `00-current-state-assessment.md` — chờ quyết định).
- Prometheus sẽ scrape thêm 3 node-exporter.

## 7. Rollback

| Tình huống | Cách làm |
|-----------|---------|
| Bootstrap lỗi, chưa join | Sửa và chạy lại (idempotent), hoặc xoá VM và tạo lại. Không ảnh hưởng cụm. |
| Join lỗi giữa chừng | Playbook tự xoá file join config và thu hồi token. Trên **chính storage node đó**: `sudo kubeadm reset -f` rồi chạy lại. Nếu node đã xuất hiện: `kubectl delete node npd-storage0X`. |
| Muốn gỡ node đã join (khi **chưa** có OSD/Rook) | `kubectl drain npd-storage0X --ignore-daemonsets` → `kubectl delete node npd-storage0X` → `kubeadm reset -f` trên storage node đó. `kubeadm reset` không ghi vào data disk. |
| Sau khi Rook đã tạo OSD | **Không** dùng bảng trên; phải theo quy trình gỡ OSD của Rook (Phase 5/Runbook) để tránh mất dữ liệu. |

Tuyệt đối không chạy `kubeadm reset` trên `npd-master`, `npd-route` hay `npd-worker0X`.

## 8. Rủi ro

| Rủi ro | Giảm thiểu |
|--------|-----------|
| Version containerd/kubeadm khác node cũ | Bắt buộc lấy từ `discover-reference.yml`; preflight fail nếu thiếu |
| `containerd-config.toml` tải về chứa credential registry | Thư mục `reference/` đã git-ignore; playbook đếm dòng có `auth/password/token` để cảnh báo |
| Disk OSD đổi tên `/dev/sdX` sau reboot | Chỉ dùng `/dev/disk/by-id`; cần `disk.EnableUUID=TRUE` |
| Taint chặn DaemonSet hệ thống | Đã kiểm tra: các DaemonSet hạ tầng đều tolerate `Exists` (mục 3.3 tài liệu 00) |
| Cilium 1.16.0 (EOL) trên node mới | `validate-storage.yml` kiểm tra agent health; nâng cấp Cilium là track riêng |
| Bootstrap token bị lộ | TTL 15 phút, `no_log`, thu hồi ngay sau join |

## 9. Chưa làm trong Phase 3

- Firewall host (ufw/nftables) cho port Ceph — phụ thuộc quyết định host network/pod network, sẽ làm ở Phase 5.
- Gắn `ceph_osd_device` vào manifest CephCluster — Phase 5.
