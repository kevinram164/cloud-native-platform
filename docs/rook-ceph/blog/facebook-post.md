🚀 Mình vừa dựng xong lớp lưu trữ Rook-Ceph cho cụm Kubernetes tự dựng (kubeadm) để dần thay NFS. Ghi lại vài điều rút ra 👇

📦 Vì sao rời NFS?
Cả cụm đang dùng MỘT NFS server cho mọi PVC (PostgreSQL, Vault, Jenkins, Grafana...). NFS chết là mọi thứ stateful chết theo, chưa kể database chạy trên file NFS thì locking/fsync luôn là nỗi lo.

🏗️ Mình chọn gì?
• 3 VM storage chuyên dụng (4 vCPU / 16 GB), mỗi VM nằm trên một datastore khác nhau
• Ceph v20 (Tentacle) + Rook v1.21, chỉ dùng RBD giai đoạn đầu
• Replica 3, min_size 2, failure domain = host
• Node storage được taint riêng, chỉ pod Ceph mới được lên

⚠️ Nói thẳng những điều hay bị bỏ qua:
• Chỉ có MỘT host ESXi → đây KHÔNG phải HA vật lý. Mất host là mất cả cụm.
• Replication ≠ backup. Xoá nhầm PVC thì Ceph cũng nhân bản cái sai ra 3 bản.

🪤 3 cái bẫy mình đã dẫm (để bạn khỏi dẫm):
1️⃣ Chart rook-ceph-cluster mặc định tạo luôn default StorageClass + dùng mọi ổ trống. Trên cụm đã có default SC thì rất nguy hiểm → phải ghi đè hết.
2️⃣ Rook 1.21 cần 3 chart (operator, ceph-csi-drivers, cluster). Cấu hình toleration/replicas đặt ở cấp OperatorConfig sẽ bị cấp Driver ghi đè bằng giá trị mặc định → khai báo ở drivers.rbd mới ăn.
3️⃣ Ceph v20 báo HEALTH_WARN vì khoá auth kiểu cũ. Khoá aes256k cần kernel 7.0+, mà Ubuntu 24.04 đang kernel 6.8 → ghim keyType: aes cho CSI và mute cảnh báo có chủ đích.

🔒 Triển khai an toàn bằng GitOps:
Argo CD sync thủ công từng bước, không prune, không finalizer, có kiểm tra sau mỗi bước. Preflight Ansible chỉ đọc, tuyệt đối không tự wipe đĩa.

📊 Kết quả kiểm thử đến lúc này (3 OSD là đĩa ảo trên cùng một host nên chỉ là baseline):
✅ Retain, mở rộng volume online, chuyển pod giữa node (10 giây), RWO chặn mount đôi, snapshot, raw block
✅ Đọc ngẫu nhiên 4k ~14k IOPS, ghi ngẫu nhiên 4k ~3.5k IOPS, ghi đơn luồng ~2 ms, ghi/đọc tuần tự ~270/640 MiB/s
✅ Cluster giữ HEALTH_OK suốt quá trình

Bước tiếp theo: kiểm thử chịu lỗi (mất MON/OSD/cả một node), rồi backup và migrate dữ liệu từ NFS.

Bài viết chi tiết mình sẽ đăng trên Viblo. Bạn nào đang cân nhắc Ceph cho K8S on-prem cứ hỏi nhé 👇

#Kubernetes #Ceph #Rook #DevOps #Storage #ArgoCD #GitOps #OnPremise
