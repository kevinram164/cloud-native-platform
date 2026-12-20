🚀 Mình vừa dựng xong lớp lưu trữ Rook-Ceph cho cụm Kubernetes tự dựng (kubeadm) để thay NFS. Ghi lại cách Ceph hoạt động và kết quả kiểm thử 👇

📦 Vì sao rời NFS?
Cả cụm đang dùng MỘT NFS server cho mọi PVC (PostgreSQL, Vault, Jenkins, Grafana...). NFS chết là mọi thứ stateful chết theo, chưa kể database chạy trên file NFS thì locking/fsync luôn là nỗi lo.

🏗️ Mình chọn gì?
• 3 VM storage chuyên dụng (4 vCPU / 16 GB), mỗi VM nằm trên một datastore khác nhau
• Ceph v20 (Tentacle) + Rook v1.21, chỉ dùng RBD (block) giai đoạn đầu
• Replica 3, min_size 2, failure domain = host
• Node storage được taint riêng, chỉ pod Ceph mới được lên

⚙️ Ceph hoạt động thế nào?
• Mọi dữ liệu là object trong RADOS. Một volume RBD bị cắt thành các object 4 MB rải khắp cụm.
• MON (3 con, bầu quorum theo Paxos) giữ "bản đồ" cụm: OSD nào sống, pool nào, quy tắc đặt dữ liệu. Mất 1 MON vẫn còn quorum 2/3.
• OSD (mỗi đĩa 1 daemon) lưu object, tự nhân bản, ping nhau để phát hiện OSD chết và tự phục hồi dữ liệu.
• MGR lo metrics, dashboard, module Prometheus.
• CRUSH là điểm hay nhất: client tự TÍNH object nằm ở đâu (object → placement group → 3 OSD trên 3 host khác nhau), không cần hỏi máy chủ metadata nào → không có nút cổ chai trung tâm.
• Ghi: client gửi tới OSD primary, primary chép sang 2 replica, đủ cả 3 mới báo xong. Thiếu 1 replica (min_size 2) vẫn đọc/ghi được, rồi tự bù lại khi OSD quay về.
• Trong K8S: PVC → ceph-csi tạo RBD image → kernel map thành /dev/rbdX trên node → format ext4 → mount vào pod. Rook là operator biến các CRD thành MON/OSD/MGR chạy trong cụm.

⚠️ Nói thẳng những điều hay bị bỏ qua:
• Chỉ có MỘT host ESXi → đây KHÔNG phải HA vật lý. Mất host là mất cả cụm.
• Replication ≠ backup. Xoá nhầm PVC thì Ceph cũng nhân bản cái sai ra 3 bản.
• Replica 3 nghĩa là 450 GB đĩa thô chỉ dùng được ~150 GB, và nên giữ dưới 70%.

🔒 Triển khai an toàn bằng GitOps:
Argo CD sync thủ công từng bước, không prune, không finalizer, có kiểm tra sau mỗi bước. Preflight Ansible chỉ đọc, tuyệt đối không tự wipe đĩa.

✅ Kiểm thử chức năng (đạt 6/6):
• Retain: xoá PVC, dữ liệu vẫn còn
• Mở rộng volume online 2 → 4 Gi, pod không restart
• Chuyển pod sang node khác, volume theo sau trong 10 giây
• RWO chặn 2 pod ghi cùng lúc (Multi-Attach), điều NFS không làm được
• Snapshot, raw block device

📊 Hiệu năng (3 OSD là đĩa ảo trên cùng một host nên chỉ là baseline):
• Đọc ngẫu nhiên 4k ~14k IOPS, ghi ngẫu nhiên 4k ~3.5k IOPS
• Ghi đơn luồng ~2 ms, fsync ~7 ms
• Ghi/đọc tuần tự ~270/640 MiB/s

🔥 Kiểm thử chịu lỗi (đạt 5/5, có tải ghi liên tục chạy suốt):
• MGR failover: standby lên active < 6 giây
• Mất 1 MON: quorum lập lại ~2 giây, I/O không gián đoạn
• Mất 1 OSD: dữ liệu degraded 75 giây, I/O vẫn chạy, tự phục hồi về HEALTH_OK
• Restart CSI plugin trên node: volume đang mount không bị ảnh hưởng
• Tắt hẳn 1 storage node: cụm chạy tiếp với 2/3, I/O khựng 11 giây lúc MON bầu lại, bật lại node thì tự phục hồi sau ~5 phút

Bước tiếp theo: đang migrate dữ liệu từ NFS sang Ceph từng ứng dụng một (Grafana, Jenkins, Harbor... đã chạy trên Ceph), giữ NFS làm đường lui cho tới khi xong hết.

Bài viết chi tiết mình sẽ đăng trên Viblo. Bạn nào đang cân nhắc Ceph cho K8S on-prem cứ hỏi nhé 👇

#Kubernetes #Ceph #Rook #DevOps #Storage #ArgoCD #GitOps #OnPremise
