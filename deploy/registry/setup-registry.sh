#!/usr/bin/env bash
# 在 master 上搭建带 TLS + Basic Auth 的私有镜像仓库
# 说明：Harbor 需要从 GitHub 下载安装包，当前网络不可达，故用 registry:2 实现同等核心能力
#       （私有命名空间、TLS、推送权限、删除开关）。Harbor 的 UI/扫描/复制策略不具备。
set -Eeuo pipefail

REG_HOST="${REG_HOST:-192.168.66.11}"
REG_PORT="${REG_PORT:-5000}"
REG_USER="${REG_USER:-supplier}"
REG_DIR=/opt/registry

install -d -m 755 "$REG_DIR"/{certs,auth,data}

# ---------- 1. 自签 CA 与服务端证书（SAN 覆盖 IP 与域名）----------
cd "$REG_DIR/certs"
if [ ! -f ca.crt ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout ca.key -out ca.crt \
    -subj "/C=CN/ST=Guangdong/L=Zhuhai/O=Supplier Lab/CN=Registry Root CA"

  openssl req -newkey rsa:2048 -nodes -keyout registry.key -out registry.csr \
    -subj "/C=CN/ST=Guangdong/L=Zhuhai/O=Supplier Lab/CN=${REG_HOST}"

  cat > san.cnf <<CNF
subjectAltName=IP:${REG_HOST},DNS:registry.local
extendedKeyUsage=serverAuth
CNF

  openssl x509 -req -in registry.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
    -out registry.crt -days 3650 -extfile san.cnf
  chmod 644 registry.crt ca.crt; chmod 600 registry.key ca.key
fi

# ---------- 2. 访问认证 ----------
if [ ! -s "$REG_DIR/auth/htpasswd" ]; then
  REG_PW="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | cut -c1-16)"
  docker run --rm httpd:2-alpine htpasswd -Bbn "$REG_USER" "$REG_PW" > "$REG_DIR/auth/htpasswd"
  chmod 644 "$REG_DIR/auth/htpasswd"
  printf '%s\n' "$REG_PW" > /root/.registry-pw; chmod 600 /root/.registry-pw
  echo "仓库账号：$REG_USER / $REG_PW （已存 /root/.registry-pw）"
fi

# ---------- 3. 启动仓库 ----------
docker rm -f registry >/dev/null 2>&1 || true
docker run -d --name registry --restart always \
  -p "${REG_PORT}:5000" \
  -v "$REG_DIR/data:/var/lib/registry" \
  -v "$REG_DIR/certs:/certs:ro" \
  -v "$REG_DIR/auth:/auth:ro" \
  -e REGISTRY_HTTP_ADDR=0.0.0.0:5000 \
  -e REGISTRY_HTTP_TLS_CERTIFICATE=/certs/registry.crt \
  -e REGISTRY_HTTP_TLS_KEY=/certs/registry.key \
  -e REGISTRY_AUTH=htpasswd \
  -e REGISTRY_AUTH_HTPASSWD_REALM='Registry Realm' \
  -e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd \
  -e REGISTRY_STORAGE_DELETE_ENABLED=true \
  registry:2

# ---------- 4. 自检 ----------
sleep 3
echo -n "匿名访问（期望 401）: "
curl -sk -o /dev/null -w '%{http_code}\n' "https://${REG_HOST}:${REG_PORT}/v2/"
echo -n "认证访问（期望 200）: "
curl -s --cacert "$REG_DIR/certs/ca.crt" -u "${REG_USER}:$(cat /root/.registry-pw)" \
  -o /dev/null -w '%{http_code}\n' "https://${REG_HOST}:${REG_PORT}/v2/"

cat <<'TIP'

下一步：让每个节点信任这张 CA（不修改 insecure-registries）

  CA=$(cat /opt/registry/certs/ca.crt)
  ssh root@<node> "install -d /etc/docker/certs.d/192.168.66.11:5000 && \
                   cat > /etc/docker/certs.d/192.168.66.11:5000/ca.crt" <<< "$CA"

然后推送：
  docker login 192.168.66.11:5000 -u supplier
  docker tag  supplier-api:stage2 192.168.66.11:5000/supplier/supplier-api:stage2
  docker push 192.168.66.11:5000/supplier/supplier-api:stage2

K8s 侧创建拉取凭据：
  kubectl -n supplier create secret docker-registry regcred \
    --docker-server=192.168.66.11:5000 --docker-username=supplier \
    --docker-password="$(cat /root/.registry-pw)" --docker-email=ops@local
TIP
