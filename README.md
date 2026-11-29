# Nova E-Commerce – Docker & Kubernetes

Multi-service e-commerce platform (web, product, user, order, payment, search, database) packaged with Docker and deployed on Kubernetes (kubeadm) on AWS EC2.

## 1. What is in this repo

```
ecommerce-project/
├── docker-compose.yml     # run everything locally with Docker Compose
├── k8s/                   # Kubernetes manifests (applied in numeric order)
│   ├── 00-namespace.yaml
│   ├── 01-secrets.yaml
│   ├── 02-postgres-storage.yaml
│   ├── 03-database.yaml
│   ├── 04-product.yaml
│   ├── 05-user.yaml
│   ├── 06-order.yaml
│   ├── 07-payment.yaml
│   ├── 08-search.yaml
│   ├── 09-web.yaml
│   ├── 10-ingress.yaml    # routing rules (needs an Ingress Controller)
│   └── 11-hpa.yaml        # pod auto-scaling (needs metrics-server)
└── rollback.sh            # deploy + automatic rollback on failure
```

## 2. Docker images

All images are on Docker Hub in one repository: `yousefzz/nova-ecommerce`, one tag per service:

| Service | Image tag | Container port |
|---------|-----------|----------------|
| web | `yousefzz/nova-ecommerce:web-v1` | 80 |
| product | `yousefzz/nova-ecommerce:product-v1` | 8000 |
| user | `yousefzz/nova-ecommerce:user-v1` | 8000 |
| order | `yousefzz/nova-ecommerce:order-v1` | 8000 |
| payment | `yousefzz/nova-ecommerce:payment-v1` | 8000 |
| search | `yousefzz/nova-ecommerce:search-v1` | 8000 |
| database | `postgres:16` (with a volume) | 5432 |

Kubernetes pulls these images automatically, so nothing needs to be built on the cluster.

## 3. Run locally with Docker Compose

Create a `.env` file next to `docker-compose.yml`:

```
POSTGRES_USER=...
POSTGRES_PASSWORD=...
POSTGRES_DB=...
JWT_SECRET=...
```

Then:

```bash
docker compose up -d
docker compose ps
```

The web service is on port 80.

## 4. Deploy on AWS EC2 with Kubernetes

### 4.1 Create the machines

Create **2 EC2 instances**, both with:

- OS: **Ubuntu**
- Size: **t3.medium or bigger** (2 vCPU, 4 GB RAM minimum)
- The **same Security Group**

| Machine | Role |
|---------|------|
| Instance 1 | Kubernetes control plane |
| Instance 2 | Kubernetes worker |

**Security Group inbound rules:**

- SSH (22) from your IP
- All traffic from the **same Security Group** (lets the nodes talk to each other: API server 6443, kubelet 10250, Flannel, etc.)
- Custom TCP `30000-32767` from your IP (NodePort range, to open the website from your browser)

### 4.2 Prepare BOTH machines (control plane and worker)

Paste this in **User data** when creating the instance, or run it as root on each machine:

```bash
#!/bin/bash
set -e
K8S_VERSION="v1.33"

# swap off
swapoff -a
sed -i '/ swap / s/^/#/' /etc/fstab

# kernel modules and network settings
cat <<EOF > /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter
cat <<EOF > /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system

# containerd
apt-get update
apt-get install -y containerd apt-transport-https ca-certificates curl gpg
mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl restart containerd
systemctl enable containerd

# kubeadm, kubelet, kubectl
mkdir -p /etc/apt/keyrings
curl -fsSL https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/ /" > /etc/apt/sources.list.d/kubernetes.list
apt-get update
apt-get install -y kubelet kubeadm kubectl
apt-mark hold kubelet kubeadm kubectl
systemctl enable kubelet
```

Check on each machine:

```bash
kubeadm version && systemctl is-active containerd
```

### 4.3 Create the cluster (control plane only)

> **Important:** the `--pod-network-cidr` flag is required. Without it Flannel crashes with `pod cidr not assigned`.

```bash
sudo kubeadm init --pod-network-cidr=10.244.0.0/16

mkdir -p $HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config

kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml
```

Save the `kubeadm join ...` command printed at the end of `kubeadm init`.

### 4.4 Join the worker (worker only)

Run the saved command with `sudo`:

```bash
sudo kubeadm join <CONTROL_PLANE_PRIVATE_IP>:6443 --token <token> --discovery-token-ca-cert-hash sha256:<hash>
```

Back on the control plane:

```bash
kubectl get nodes
```

Wait until both nodes are `Ready`.

### 4.5 Install the cluster add-ons (control plane)

A plain kubeadm cluster has no default storage, no Ingress Controller and no metrics. Install them once per cluster, **before** deploying the project.

**Storage (local-path) and make it the default StorageClass.** Without it the database PVC stays `Pending`:

```bash
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.30/deploy/local-path-storage.yaml
kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
```

**Ingress Controller (nginx).** Without it `10-ingress.yaml` does nothing:

```bash
kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.12.1/deploy/static/provider/baremetal/deploy.yaml
kubectl wait --namespace ingress-nginx --for=condition=ready pod --selector=app.kubernetes.io/component=controller --timeout=180s
```

**Metrics Server.** Without it the HPA shows `<unknown>`:

```bash
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl patch deployment metrics-server -n kube-system --type=json -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
```

### 4.6 Deploy the project (control plane)

```bash
git clone https://github.com/Joe-A7medd/ecommerce-project.git
cd ecommerce-project
bash rollback.sh
```

`rollback.sh` applies everything in `k8s/` and waits for each deployment. If a deployment fails to become ready, it automatically runs `kubectl rollout undo` for it.

### 4.7 Verify

```bash
kubectl get pods -n ecommerce          # all pods 1/1 Running
kubectl get hpa -n ecommerce           # targets show a % (not <unknown>)
kubectl get ingress -n ecommerce
kubectl get svc -n ecommerce
kubectl get svc -n ingress-nginx       # NodePort of the Ingress Controller
```

### 4.8 Open the website

The cluster has no cloud load balancer, so `LoadBalancer` services keep `EXTERNAL-IP` as `<pending>`. This is expected. Use the **NodePort** on the **worker's public IP**:

```
http://<WORKER_PUBLIC_IP>:<NODEPORT>
```

- Directly to the web service: the port shown for `web` in `kubectl get svc -n ecommerce` (the number after `8080:`).
- Through the Ingress: the HTTP NodePort of `ingress-nginx-controller` in `kubectl get svc -n ingress-nginx`.

Make sure the Security Group allows that port.

## 5. Updating the app and rollback

1. Push the new image to Docker Hub with a **new tag** (for example `product-v2`).
2. Change the `image:` line in the matching file in `k8s/`.
3. Run `bash rollback.sh`.

Kubernetes replaces pods gradually (rolling update) so the site stays up. If the new version never becomes ready, the script rolls back to the previous one.

Manual commands:

```bash
kubectl rollout history deployment/product -n ecommerce
kubectl rollout undo deployment/product -n ecommerce
```

## 6. Auto-scaling

`k8s/11-hpa.yaml` scales web, product, user, order, payment and search between 1 and 4 pods when average CPU passes 70%. Each deployment has `resources.requests`, which the HPA needs. The database is not scaled.

## 7. Notes for the next developer

- Docker, Docker Compose, Kubernetes and rollback are done here. Still to do: CI/CD (Jenkins), Terraform, Ansible, Prometheus/Grafana and the Nginx reverse proxy.
- To automate the cluster setup with Ansible/Terraform, the steps in sections 4.1 to 4.5 must be included, especially `--pod-network-cidr=10.244.0.0/16`, Flannel, the default StorageClass, the Ingress Controller and metrics-server.
- `01-secrets.yaml` contains **test values only**. Replace them before any real use.
- All images use per-service `-v1` tags; use new tags for updates so rollback works.
