# Phase 7 — Kiểm thử và nghiệm thu Rook-Ceph

> Trạng thái: **đã phê duyệt** (2026-12-19) nhóm A + B; nhóm C (gồm C5, chạy cuối, ngoài giờ cao điểm) xác nhận từng bài trước khi chạy.
> Tiền đề: Phase 6 hoàn tất, namespace `ceph-smoke` đã dọn sạch (không PV `ceph-rbd-test`, `rbd ls ceph-rbd-pool` rỗng).

## 1. WHY

Phase 5–6 chứng minh cluster **chạy được**. Phase 7 chứng minh nó **đáng tin để chứa dữ liệu thật** trước khi migrate từ NFS (Phase 10):

- Các hành vi Kubernetes mà ứng dụng stateful phụ thuộc: Retain, mở rộng online, RWO, di chuyển pod, snapshot Retain.
- Hiệu năng nền (baseline) để so sánh sau này và để quyết định workload nào nên chuyển.
- Hành vi khi hỏng một thành phần: dữ liệu còn, I/O tiếp tục, cluster tự hồi phục.

## 2. Nguyên tắc an toàn

- Mọi kiểm thử chạy trong namespace riêng **`ceph-test`**; không đụng PVC/PV ứng dụng, không đụng `nfs-csi`.
- **fio chỉ trên PVC test** (`ceph-rbd-test`). Không chạy fio trên NFS — NFS là storage production dùng chung.
- **Nhóm C (sự cố)** chỉ chạy khi `HEALTH_OK` + mọi PG `active+clean`, **từng bài một**, mỗi bài cần xác nhận riêng, và phải về lại `HEALTH_OK` trước bài kế tiếp.
- Không cordon/drain node ứng dụng; không `rbd rm`, `ceph osd purge`, `wipefs` hay bất kỳ lệnh phá huỷ nào.
- Không kiểm thử mất 2 node/2 OSD cùng lúc: với `min_size 2` I/O sẽ **dừng** — đó là thiết kế, không cần chứng minh trên cluster thật.

## 3. Bước 0 — Tiền kiểm (read-only)

```bash
TOOLS="kubectl -n rook-ceph exec deploy/rook-ceph-tools --"
$TOOLS ceph status                                   # HEALTH_OK, 3/3 OSD up/in
$TOOLS ceph pg stat                                  # 100% active+clean
$TOOLS ceph osd pool autoscale-status | grep ceph-rbd-pool   # PG_NUM đã lên 128 (hết scaling)
kubectl get ns ceph-smoke                            # NotFound
kubectl get pv | grep -c ceph-rbd                    # 0
$TOOLS rbd ls ceph-rbd-pool                          # rỗng
kubectl create ns ceph-test
```

## 4. Nhóm A — Chức năng

Biến dùng chung:

```bash
NS=ceph-test
TOOLS="kubectl -n rook-ceph exec deploy/rook-ceph-tools --"
pod() {  # pod <name> <pvc> [node]
cat <<EOF | kubectl -n $NS apply -f -
apiVersion: v1
kind: Pod
metadata: { name: $1 }
spec:
  ${3:+nodeName: $3}
  containers:
    - name: c
      image: busybox:1.36
      command: ["sh", "-c", "sleep 36000"]
      volumeMounts: [{ name: d, mountPath: /data }]
  volumes: [{ name: d, persistentVolumeClaim: { claimName: $2 } }]
EOF
}
pvc() {  # pvc <name> <storageclass> <size>
cat <<EOF | kubectl -n $NS apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: $1 }
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: $2
  resources: { requests: { storage: $3 } }
EOF
}
```

### A1 — `ceph-rbd` (Retain): xoá PVC không mất dữ liệu

```bash
pvc retain ceph-rbd 2Gi; pod a1 retain
kubectl -n $NS wait pod/a1 --for=condition=Ready --timeout=180s
kubectl -n $NS exec a1 -- sh -c 'echo retain-ok > /data/f && sync'
PV=$(kubectl -n $NS get pvc retain -o jsonpath='{.spec.volumeName}')
IMG=$(kubectl get pv $PV -o jsonpath='{.spec.csi.volumeAttributes.imageName}'); echo $PV $IMG
kubectl -n $NS delete pod a1 && kubectl -n $NS delete pvc retain
kubectl get pv $PV                                    # STATUS Released
$TOOLS rbd ls ceph-rbd-pool | grep $IMG               # image vẫn còn
```

Đạt: PV `Released`, RBD image còn nguyên.

Dọn (chuẩn cho PV Retain — để provisioner tự xoá, không `rbd rm` tay):

```bash
kubectl patch pv $PV -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'
sleep 15; kubectl get pv $PV                          # NotFound
$TOOLS rbd ls ceph-rbd-pool | grep -c $IMG            # 0
```

### A2 — Mở rộng online

```bash
pvc expand ceph-rbd-test 2Gi; pod a2 expand
kubectl -n $NS wait pod/a2 --for=condition=Ready --timeout=180s
kubectl -n $NS exec a2 -- df -h /data                 # ~2G
kubectl -n $NS patch pvc expand -p '{"spec":{"resources":{"requests":{"storage":"4Gi"}}}}'
sleep 120
kubectl -n $NS get pvc expand                         # CAPACITY 4Gi
kubectl -n $NS exec a2 -- df -h /data                 # ~3.9G, pod không restart
```

Đạt: dung lượng mới thấy trong pod, `RESTARTS` = 0. Hai giai đoạn: resizer mở rộng RBD image (~5 s), sau đó kubelet mở rộng ext4 online ở chu kỳ sync volume kế tiếp (~60–90 s, event `FileSystemResizeSuccessful`). Trước khi kubelet chạy, PVC vẫn hiện dung lượng cũ — không phải lỗi.

### A3 — Di chuyển pod sang node khác (giữ dữ liệu)

```bash
pvc move ceph-rbd-test 1Gi; pod a3 move npd-worker02
kubectl -n $NS wait pod/a3 --for=condition=Ready --timeout=180s
kubectl -n $NS exec a3 -- sh -c 'echo move-ok > /data/f && sync'
kubectl -n $NS delete pod a3 --wait
pod a3 move npd-worker03
kubectl -n $NS wait pod/a3 --for=condition=Ready --timeout=180s
kubectl -n $NS exec a3 -- cat /data/f                  # move-ok
```

Đạt: dữ liệu theo volume sang node mới; thời gian detach/attach ghi lại.

### A4 — RWO chặn mount đồng thời trên 2 node

```bash
pod a4 move npd-worker04                              # PVC "move" đang dùng bởi a3 trên worker03
sleep 60; kubectl -n $NS describe pod a4 | grep -iE "multi-attach|FailedAttach"
kubectl -n $NS delete pod a4
```

Đạt: `a4` kẹt `ContainerCreating` với `Multi-Attach error` — RWO bảo vệ khỏi ghi đồng thời (khác NFS).

### A5 — Snapshot `Retain`

```bash
cat <<EOF | kubectl -n $NS apply -f -
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata: { name: a5 }
spec:
  volumeSnapshotClassName: ceph-rbd-snapclass
  source: { persistentVolumeClaimName: move }
EOF
kubectl -n $NS wait volumesnapshot/a5 --for=jsonpath='{.status.readyToUse}'=true --timeout=120s
VSC=$(kubectl -n $NS get volumesnapshot a5 -o jsonpath='{.status.boundVolumeSnapshotContentName}')
kubectl -n $NS delete volumesnapshot a5
kubectl get volumesnapshotcontent $VSC                # vẫn còn (Retain)
kubectl patch volumesnapshotcontent $VSC --type merge -p '{"spec":{"deletionPolicy":"Delete"}}'
kubectl delete volumesnapshotcontent $VSC             # dọn qua CSI, không rbd rm tay
```

Đạt: VolumeSnapshotContent còn sau khi xoá VolumeSnapshot; dọn qua CSI thành công.

### A6 — Raw block (`volumeMode: Block`)

```bash
cat <<EOF | kubectl -n $NS apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: block }
spec:
  accessModes: [ReadWriteOnce]
  volumeMode: Block
  storageClassName: ceph-rbd-test
  resources: { requests: { storage: 1Gi } }
---
apiVersion: v1
kind: Pod
metadata: { name: a6 }
spec:
  containers:
    - name: c
      image: busybox:1.36
      command: ["sh", "-c", "sleep 36000"]
      volumeDevices: [{ name: d, devicePath: /dev/xvda }]
  volumes: [{ name: d, persistentVolumeClaim: { claimName: block } }]
EOF
kubectl -n $NS wait pod/a6 --for=condition=Ready --timeout=180s
kubectl -n $NS exec a6 -- ls -l /dev/xvda
```

Đạt: thiết bị block xuất hiện trong pod.

## 5. Nhóm B — Hiệu năng (baseline)

```bash
kubectl -n $NS apply -f docs/rook-ceph/validation/fio-job.yaml
# Theo dõi song song ở terminal khác:
watch -n5 "$TOOLS ceph status | sed -n '/io:/,\$p'"
kubectl -n $NS logs -f job/fio                       # ~7–8 phút
kubectl -n $NS delete job fio && kubectl -n $NS delete pvc fio
```

Ghi kết quả vào bảng mục 8. Đây là **baseline**, không có ngưỡng tuyệt đối vì 3 OSD là đĩa ảo trên cùng một host ESXi. Tham chiếu để đánh giá:

| Bài | Ý nghĩa | Mức cần lưu ý |
|-----|---------|--------------|
| T6.6 randwrite 4k qd1 | Độ trễ ghi đơn luồng (1 write = 3 replica + ack) | trung bình > 10 ms: database nhỏ vẫn chạy nhưng chậm hơn NFS async |
| T6.7 fdatasync 4k | Mẫu WAL của PostgreSQL / etcd | p99 > 20 ms: không phù hợp cho DB ghi nhiều |
| T6.1/T6.3 | IOPS ngẫu nhiên — quyết định có nên chuyển DB | — |
| T6.4/T6.5 | Băng thông tuần tự — backup/restore, Jenkins workspace | — |

Trong lúc chạy: theo dõi CPU/RAM storage node trên Grafana, `ceph status` không được có `slow ops`.

## 6. Nhóm C — Khả năng chịu lỗi (mỗi bài cần xác nhận riêng)

Chuẩn bị một tải ghi liên tục để chứng minh I/O không gián đoạn:

```bash
pvc io ceph-rbd-test 1Gi
cat <<EOF | kubectl -n $NS apply -f -
apiVersion: v1
kind: Pod
metadata: { name: io }
spec:
  containers:
    - name: c
      image: busybox:1.36
      command: ["sh", "-c", "i=0; while true; do i=\$((i+1)); echo \"\$(date +%T) \$i\" >> /data/log; sync; sleep 1; done"]
      volumeMounts: [{ name: d, mountPath: /data }]
  volumes: [{ name: d, persistentVolumeClaim: { claimName: io } }]
EOF
# Kiểm tra liên tục sau mỗi bài: khoảng trống thời gian trong log = I/O bị treo
kubectl -n $NS exec io -- tail -3 /data/log
```

Trước **mỗi** bài: `$TOOLS ceph status` = `HEALTH_OK`, PG 100% `active+clean`.

| Bài | Hành động | Kỳ vọng | Đạt khi |
|-----|-----------|---------|---------|
| C1 MGR failover | (a) `kubectl -n rook-ceph delete pod -l app=rook-ceph-mgr,mgr_role=active` — pod mới cùng tên thường lên kịp và giữ active; (b) `$TOOLS ceph mgr fail` để buộc standby lên | Sau (b) mgr còn lại thành active trong < 1 phút; dashboard `npd-ceph.co` và target Prometheus chuyển theo | `ceph mgr stat` đổi active; dashboard vào lại được |
| C2 Mất 1 MON | `kubectl -n rook-ceph delete pod -l app=rook-ceph-mon,ceph_daemon_id=c` | Quorum 2/3 giữ nguyên, I/O không gián đoạn; pod mon-c tạo lại | `ceph quorum_status` về 3; log `io` liên tục |
| C3 Mất 1 OSD (process) | `kubectl -n rook-ceph delete pod -l ceph-osd-id=2` | PG `degraded` vài giây, I/O tiếp tục (`min_size 2`), OSD lên lại, PG về `active+clean` | log `io` không khoảng trống > vài giây; `HEALTH_OK` lại |
| C4 Restart CSI node plugin | `N=$(kubectl -n ceph-test get pod io -o jsonpath='{.spec.nodeName}')`; `kubectl -n rook-ceph delete pod --field-selector spec.nodeName=$N -l app=rook-ceph.rbd.csi.ceph.com-nodeplugin` (kiểm tra label bằng `--show-labels` trước) | Mount krbd không bị ảnh hưởng (kernel giữ thiết bị) | log `io` liên tục; pod `io` không restart |
| C5 Mất 1 storage node | Trên `npd-storage03`: `sudo systemctl poweroff` (hoặc Shut Down Guest OS trên vSphere); chờ 5 phút; bật lại VM | MON 2/3, OSD 2/3, PG `undersized+degraded`, I/O tiếp tục; **không** rebalance (chỉ 3 host, failure domain host); khi node lên, recovery tự chạy | log `io` liên tục; sau khi bật lại về `HEALTH_OK`, ghi thời gian recovery |

Ghi chú C5:

- Trước C5: `$TOOLS ceph osd set noout` để Ceph không đánh dấu OSD `out` trong lúc bảo trì có kế hoạch; **sau khi node lên**: `$TOOLS ceph osd unset noout`.
- Không chọn node đang giữ mgr active (xem `ceph mgr stat`) để tách biệt với C1.
- Giữ thời gian tắt < 10 phút: Rook `monOutTimeout` mặc định 10 phút, quá ngưỡng operator sẽ thử failover mon sang node khác (không có node storage thứ 4 nên chỉ sinh lỗi/nhiễu).
- Theo dõi: `watch -n5 "$TOOLS ceph status"`; `kubectl get nodes`; pod Ceph trên storage03 sẽ `Terminating`/`Pending` — **không** force delete.
- Đây là mô phỏng mất **VM**, không phải mất host ESXi. Mất host ESXi = mất toàn bộ cluster; không kiểm thử và không có HA cho kịch bản đó.

## 7. Dọn dẹp

```bash
kubectl delete ns ceph-test
kubectl get pv | grep ceph-rbd                         # không còn
kubectl get volumesnapshotcontent                      # không còn
sleep 60; $TOOLS rbd ls ceph-rbd-pool                  # rỗng
$TOOLS rbd trash ls ceph-rbd-pool                      # rỗng
$TOOLS ceph osd dump | grep flags                      # không còn noout
```

PV nào còn sót của `ceph-rbd` (Retain) → dùng cách dọn ở A1 (patch `Delete`), không `rbd rm` tay.

## 8. Bảng kết quả

| Bài | Kết quả | Số liệu / ghi chú |
|-----|---------|-------------------|
| A1 Retain | ✅ Đạt | Xoá PVC → PV `Released`, image `csi-vol-*` còn; patch `Delete` → PV + image bị xoá qua CSI trong < 15 s |
| A2 Expand online | ✅ Đạt | 2Gi → 4Gi (`df` 1.9G → 3.9G), pod không restart; RBD resize ~5 s, ext4 resize bởi kubelet ~82 s |
| A3 Move pod | ✅ Đạt | worker02 → worker03, dữ liệu `move-ok` còn nguyên; detach/attach + pod Ready: **10 s** |
| A4 RWO Multi-Attach | ✅ Đạt | Pod thứ hai trên worker04 kẹt `ContainerCreating`, `FailedAttachVolume: Multi-Attach error ... already used by pod(s) a3` |
| A5 Snapshot Retain | ✅ Đạt | Xoá VolumeSnapshot → VolumeSnapshotContent (`Retain`) + image `csi-snap-*` còn; patch `Delete` + xoá content → dọn sạch qua CSI |
| A6 Raw block | ✅ Đạt | `/dev/xvda` là block device (`brw-rw----`), `dd` 10 MB không lỗi (không phải số đo hiệu năng — chưa `oflag=direct`) |
| T6.1 randwrite 4k qd32 | ✅ | 3,506 IOPS, lat avg 9.1 ms, p99 24 ms |
| T6.2 randread 4k qd32 | ✅ | 14.2k IOPS (55.6 MiB/s), lat avg 2.2 ms, p99 6.5 ms |
| T6.3 randrw 70/30 4k qd16 | ✅ | read 3,817 IOPS (p99 6.1 ms) / write 1,639 IOPS (p99 14.4 ms) |
| T6.4 seqwrite 1M | ✅ | 270 MiB/s (backend ~800 MB/s với replica 3), lat avg 59 ms; prefill 238 MiB/s |
| T6.5 seqread 1M | ✅ | 642 MiB/s; có thể một phần từ BlueStore cache (file 4 GiB < tổng cache 3 OSD) |
| T6.6 randwrite 4k qd1 | ✅ | 463 IOPS, lat avg 2.15 ms, p99 5.9 ms |
| T6.7 fdatasync 4k | ✅ sát ngưỡng | 141 IOPS, sync avg 7.0 ms, p99 18.2 ms (ngưỡng lưu ý 20 ms) |

Lần 2 (2026-12-19 22:23, job có prefill) là số chính thức. Lần 1 bị loại vì randread đo trên file chưa ghi kín (47.7k IOPS, phóng đại bởi ext4 unwritten extents); các bài ghi giữa hai lần chênh < 5%.

Nhóm C chạy với pod `io` ghi + `sync` mỗi giây; "không gián đoạn" = `awk` trên `/data/log` không thấy khoảng trống > 2 s.

| Bài | Kết quả | Số liệu / ghi chú |
|-----|---------|-------------------|
| C1 MGR failover | ✅ Đạt | (a) Xoá pod mgr-a active: pod mới lên trên storage03 sau ~10 s và **giữ lại vai trò active** (beacon cùng tên đến trước `mon_mgr_beacon_grace` 30 s nên standby không được promote); Prometheus scrape theo sang pod mới, `ceph_health_status` = 0. (b) `ceph mgr fail`: mgr-b active sau < 6 s, mgr-a thành standby. `HEALTH_OK`, 129 PG `active+clean`, log `io` không có khoảng trống |
| C2 MON loss | ✅ Đạt | Xoá pod mon-c (storage03): mon tắt có SIGTERM → election ngay, quorum lập lại sau ~2 s (`election_epoch` 22, leader vẫn `a`); pod mới Running ~30 s; cửa sổ quá ngắn nên không có `MON_DOWN` trong log. Log `io` không khoảng trống. Mất MON kéo dài kiểm ở C5 |
| C3 OSD loss | ✅ Đạt | Xoá pod osd-2: `osd.2 marked itself down` < 1 s; `PG_DEGRADED` 45 PG / 33% object, không PG `down`/`incomplete`; pod mới (4 init container) → `osd.2 boot` sau **68 s**; recovery 7 s → `HEALTH_OK`. Tổng thời gian degraded: **75 s**. Không rebalance (chưa tới `mon_osd_down_out_interval` 600 s). Log `io` không khoảng trống |
| C4 CSI nodeplugin restart | ✅ Đạt | Xoá `rook-ceph.rbd.csi.ceph.com-nodeplugin` trên worker01 (node của `io`; label ceph-csi-operator khác Rook cũ nên chọn theo tên): pod mới `3/3 Running` sau ~13 s; `io` restart 0, `/dev/rbd2` vẫn mount `/data`, log không khoảng trống (krbd do kernel giữ, không phụ thuộc pod plugin) |
| C5 Storage node loss | ✅ Đạt (I/O stall 11 s, đã chấp nhận — xem tiêu chí 3 mục 9) | `noout` → `systemctl poweroff` storage03 lúc 23:04:08: `osd.2` down ngay, quorum `a,b` lập lại ~23:04:20, 47 PG `active+undersized+degraded`, không PG `down`/`incomplete`, không rebalance. **Log `io` có 1 khoảng trống 11 s (23:04:15 → 23:04:26)** trùng lúc mon-c rời quorum + election; sau đó ghi bình thường suốt ~8 phút chạy 2/3. Bật lại VM ~23:08; node `Ready` ~23:11 (pod cũ đã bị evict sau 300 s, phải tạo lại); `osd.2 boot` 23:12:50, peering 1 PG → khoảng trống 3 s; `HEALTH_OK` 23:13:02. Thời gian recovery: ~5 phút từ lúc bật VM, ~12 s từ `osd.2 boot`. Sau reboot chrony lệch 1.6 ms, skew mon-c 0. Bài học: khi bảo trì có kế hoạch, giữ VM tắt < 5 phút (trước `tolerationSeconds` 300) và < 10 phút (`monOutTimeout`) |

## 9. Tiêu chí chấp nhận Phase 7

1. Nhóm A đạt 6/6.
2. Nhóm B chạy xong, không lỗi I/O, không `slow ops`; số liệu ghi vào mục 8 và quyết định sơ bộ workload nào phù hợp chuyển sang Ceph.
3. Nhóm C: mọi bài đã được phê duyệt chạy đều đạt — không mất dữ liệu, cluster tự về `HEALTH_OK`; I/O của pod `io` không gián đoạn quá vài giây với C1–C4. Với C5 (mất cả 1 storage node), chấp nhận I/O treo **~10–15 s** trong lúc MON bầu lại quorum (đo được 11 s, 2026-12-19); ứng dụng chuyển sang Ceph phải chịu được mức này (timeout I/O/DB ≥ 30 s).
4. Sau dọn dẹp: không còn PV/RBD image/snapshot test, không còn cờ `noout`, Ceph `HEALTH_OK`.
5. Không ứng dụng nào bị ảnh hưởng (Argo CD các app khác Synced/Healthy; không PVC NFS nào thay đổi).

## 10. Rollback và rủi ro

| Rủi ro | Mức | Giảm thiểu / rollback |
|--------|-----|----------------------|
| fio làm bão hoà mạng LAN/datastore dùng chung với ứng dụng | Trung bình | Mỗi bài 60 s, tổng ~8 phút; chạy ngoài giờ cao điểm; `kubectl delete job fio` để dừng ngay |
| C5 làm 1 trong 3 replica vắng mặt; nếu thêm 1 node hỏng trong lúc đó → I/O dừng | Trung bình | Chỉ chạy khi 2 node còn lại khoẻ; thời gian ngắn; `noout`; bật lại VM ngay nếu có bất thường |
| Pod Ceph kẹt `Terminating` khi node tắt | Thấp | Bình thường với node NotReady; tự giải quyết khi node lên; không force delete |
| Sót PV Retain / snapshot sau kiểm thử | Thấp | Mục 7; dọn qua CSI |
| Image `alpine`/`busybox` không kéo được | Thấp | Mirror qua Harbor |
