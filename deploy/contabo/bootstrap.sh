#!/usr/bin/env bash
# One-time setup of a fresh Contabo VPS (Ubuntu 24.04) as a single-node k3s
# host for the webapp. Run as root, once, after your SSH key is installed:
#
#   LE_EMAIL=you@example.com DOMAIN=app.example.com bash bootstrap.sh
#
# What it does: OS updates + automatic security updates, a firewall that
# exposes only SSH/HTTP/HTTPS, key-only SSH, k3s (native, with its bundled
# Traefik ingress), and cert-manager with a Let's Encrypt issuer.
# The Kubernetes API (6443) is NOT opened to the internet: reach it over an
# SSH tunnel (see deploy/README.md). Safe to re-run.
set -euo pipefail
: "${LE_EMAIL:?Set LE_EMAIL (certificate expiry notices go there)}"
: "${DOMAIN:?Set DOMAIN (the hostname the app will be served on)}"
[ "$(id -u)" = 0 ] || { echo "Run as root." >&2; exit 1; }

echo "== 1/5 OS updates"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y && apt-get upgrade -y
apt-get install -y ufw fail2ban unattended-upgrades curl ca-certificates
dpkg-reconfigure -f noninteractive unattended-upgrades

echo "== 2/5 SSH: keys only"
if [ -s /root/.ssh/authorized_keys ]; then
  cat > /etc/ssh/sshd_config.d/10-hardening.conf <<'SSH'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
SSH
  systemctl reload ssh
else
  echo "   SKIPPED: no /root/.ssh/authorized_keys. Add your key first, or"
  echo "   password login stays on (and disabling it would lock you out)."
fi

echo "== 3/5 Firewall"
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp
ufw allow 80/tcp
ufw allow 443/tcp
# k3s pod and service networks must be able to talk to the node.
ufw allow from 10.42.0.0/16 to any
ufw allow from 10.43.0.0/16 to any
ufw --force enable

echo "== 4/5 k3s"
if ! command -v k3s >/dev/null 2>&1; then
  curl -sfL https://get.k3s.io | INSTALL_K3S_CHANNEL=stable sh -s - \
    --write-kubeconfig-mode 600 \
    --secrets-encryption \
    --tls-san "$DOMAIN"
fi
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
until kubectl get nodes 2>/dev/null | grep -q ' Ready'; do sleep 3; done
kubectl get nodes

echo "== 5/5 cert-manager + Let's Encrypt issuer"
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/latest/download/cert-manager.yaml
kubectl -n cert-manager rollout status deploy/cert-manager-webhook --timeout=180s
cat <<YAML | kubectl apply -f -
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    email: ${LE_EMAIL}
    privateKeySecretRef:
      name: letsencrypt-account-key
    solvers:
      - http01:
          ingress:
            class: traefik
YAML

cat <<DONE

Done. Next:
  1. Point a DNS A record for ${DOMAIN} at this server's IP.
  2. From your Mac, tunnel to the API and check it answers:
       ssh -L 6443:127.0.0.1:6443 root@${DOMAIN}
       scp root@${DOMAIN}:/etc/rancher/k3s/k3s.yaml ~/.kube/billskills.yaml
       KUBECONFIG=~/.kube/billskills.yaml kubectl get nodes
  3. Tell Claude the cluster is up: the Helm chart and deploy workflow come next.
DONE
