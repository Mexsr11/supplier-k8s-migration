FROM node:20-bookworm-slim AS build
WORKDIR /workspace

# 国内构建必须换源，否则 npm ci 会在 registry.npmjs.org 上卡住
RUN npm config set registry https://registry.npmmirror.com

COPY package.json package-lock.json ./
RUN npm ci

COPY . .
RUN npm run build

FROM nginxinc/nginx-unprivileged:1.27-alpine
# 生产配置：监听 8080（非特权端口），/api 反代到 supplier-api:8081
COPY nginx-k8s.conf /etc/nginx/conf.d/default.conf
COPY --from=build --chown=101:101 /workspace/dist /usr/share/nginx/html
EXPOSE 8080
