# storage-nodes

Ansible chuẩn bị và join `npd-storage01..03` (worker chuyên cho Rook-Ceph) vào cụm `npd-k8s`.
Chỉ thay đổi 3 storage VM; `npd-master` chỉ dùng để tạo token/kubectl, `npd-worker01` chỉ đọc.

Hướng dẫn đầy đủ, tiêu chí nghiệm thu và rollback: [`docs/rook-ceph/05-worker-bootstrap.md`](../../../docs/rook-ceph/05-worker-bootstrap.md).

```bash
cp inventories/storage/hosts.yml.example inventories/storage/hosts.yml
ansible-galaxy collection install -r requirements.yml -p ./collections
ansible-playbook playbooks/discover-reference.yml   # read-only
ansible-playbook playbooks/preflight.yml            # read-only
ansible-playbook playbooks/bootstrap-storage.yml --check --diff
```
