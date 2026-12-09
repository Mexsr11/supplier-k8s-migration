# Supplier System · 单机到 Kubernetes 云原生迁移

把一套已经上线的供应商信息管理系统，从「单机 systemd + JAR + Nginx + 本地 MySQL」迁移到 Kubernetes。仓库里是**运维交付物**：容器化定义、K8s 清单、迁移决策记录与踩坑复盘。业务源码不在本仓库。

> 说明：这是一次真实的迁移实践，不是照抄模板。下文所有数字均为实测，未实测的部分会明确标注「未做」。

---

## 1. 迁移边界

| 组件 | 决策 | 原因 |
|---|---|---|
| Vue 前端 | **迁入集群** | 静态资源无状态，多副本无副作用 |
| Spring Boot API | **迁入集群** | JWT 无状态，可水平扩展 |
| MySQL | **留在集群外** | 单实例放进 StatefulSet 并不会获得高可用，反而拉长故障域；用 Service+Endpoints 暴露为集群内域名 |
| 附件目录 | **NFS RWX PV** | hostPath 跨节点不可见，实测出现「一台能下载、另一台 404」 |
| Nginx | **职责拆分** | Ingress（或 NodePort）管入口，容器内 Nginx 只管静态与 `/files/` |
| Harbor / Jenkins / Prometheus / Alertmanager | **均已部署** | Harbor 2.15.5（node02，TLS + 项目隔离，admin 可登录）；Jenkins（master，Freestyle 任务 `supplier-api-cd` 构建→推镜像→滚动更新已跑通）；Prometheus + Grafana + Alertmanager（`monitoring` 命名空间，8 个抓取目标含业务指标） |

**没有原样搬进集群的组件是 0 个** —— 应用层都做了配置外置与健康端点改造，数据层全部保留原状。

---

## 2. 架构

```text
                     ┌──────────── 客户端 ────────────┐
                     │  http://<node>:30080           │
                     └──────────────┬─────────────────┘
                                    │ NodePort
                    ┌───────────────▼────────────────┐
                    │  Service supplier-web (80)     │
                    │  Deployment supplier-web ×2    │
                    │  nginx-unprivileged, uid 101   │
                    │  ├─ /            静态 + SPA     │
                    │  ├─ /files/      NFS 只读       │
                    │  └─ /api/  ──► supplier-api:8081│
                    └───────────────┬────────────────┘
                                    │ ClusterIP
                    ┌───────────────▼────────────────┐
                    │  Service supplier-api (8081)   │
                    │  Deployment supplier-api ×2    │
                    │  Spring Boot, uid 10001        │
                    └───────────────┬────────────────┘
                                    │ Service + 手动 Endpoints
                    ┌───────────────▼────────────────┐
                    │  mysql-external  ──► 集群外 MySQL │
                    │  192.168.66.11:3306            │
                    └────────────────────────────────┘

   共享存储：NFS 192.168.66.11:/srv/nfs/supplier-uploads
            → PV(supplier-uploads-pv) → PVC(RWX) → API 读写 / Web 只读
```

集群：Kubernetes **v1.30.14**，1 control-plane + 2 worker，Calico **3.28.2**，Pod CIDR `10.244.0.0/16`。

### 运行时组件与入口

| 组件 | 部署方式 | 入口 | 说明 |
|---|---|---|---|
| 应用（API + Web） | K8s Deployment ×2 ×2 | `http://<node>:30080` | 镜像从私有仓库拉取 |
| Prometheus | K8s Deployment | `http://<node>:30090` | 6 个抓取目标全部 up |
| Grafana | K8s Deployment | `http://<node>:30300` | 已预置 Prometheus 数据源 |
| Jenkins | K8s Deployment | `http://<node>:30808` | 控制器，未装插件 |
| 私有镜像仓库 | master 上的容器（非 K8s） | `https://192.168.66.11:5000` | TLS + Basic Auth |
| 集群外 MySQL | 集群外，Service+Endpoints 接入 | `mysql-external:3306` | 数据不迁 |

> 全部为 NodePort 暴露（实验环境无 Ingress Controller）。生产应改为 Ingress + 域名 + TLS。

---

## 3. 目录结构

```text
deploy/
├── docker/
│   ├── api/   Dockerfile(多阶段) · settings-docker.xml(Maven 镜像) · .dockerignore
│   └── web/   Dockerfile(多阶段) · nginx-k8s.conf(生产) · nginx-stage2-test.conf(联调)
├── registry/
│   └── setup-registry.sh      私有仓库：自签 CA + htpasswd + registry:2（幂等，可重跑）
├── k8s/
│   ├── 00-namespace.yaml
│   ├── 10-mysql-external.yaml              Service + Endpoints 接入集群外数据库
│   ├── 15-storage.yaml                     NFS 静态 PV + RWX PVC
│   ├── 20-api.yaml                         Deployment + Service（探针/资源/安全上下文）
│   ├── 30-web.yaml                         Deployment + NodePort Service
│   ├── 40-secret.example.yaml              Secret 模板（真实值不入库）
│   ├── 50-monitoring.yaml                  Prometheus + node-exporter + Grafana + RBAC
│   ├── 55-grafana-dashboards.yaml          集群总览看板（7 面板）
│   ├── 56-grafana-business-dashboard.yaml  业务看板（11 面板：QPS/P95/JVM/GC/连接池）
│   ├── 60-jenkins.yaml                     Jenkins（挂 docker.sock + kubectl）
│   ├── 70-metrics-server.yaml              metrics-server（含 APIService）
│   ├── 80-hpa.yaml                         HPA：min 2 / max 3，CPU 70%
│   ├── 90-governance.yaml                  Quota + LimitRange + PDB + NetworkPolicy
│   └── 91-alerting.yaml                    Alertmanager + 7 条告警规则
└── jenkins/
    └── supplier-api-cd.xml                 流水线任务定义（构建 → 推送 → 滚动更新）
```

---

## 4. 关键设计

### 4.1 探针分层：liveness 不含数据库

```yaml
livenessProbe:  /actuator/health/liveness    # 只看进程存活
readinessProbe: /actuator/health/readiness   # readinessState + db
```

数据库抖动时**摘流量而不是重启容器**。如果 liveness 也依赖 db，一次数据库抖动会让所有副本进入重启循环，把故障放大。

### 4.2 startupProbe 解决 JVM 冷启动

应用启动实测 **9.1 秒**。只用 liveness 时，`initialDelaySeconds` 很难设：短了会被反复重启，长了真卡死时要等很久。startupProbe 在启动期间独占判断，成功后交给 liveness。

### 4.3 非 root + 只读根文件系统

| 组件 | 运行用户 | 可写路径 |
|---|---|---|
| API | `10001:10001` | `/tmp`(emptyDir)、`/data/uploads`(PVC) |
| Web | `101`(nginx) | `/tmp`、`/var/cache/nginx`(emptyDir) |

两者都 `allowPrivilegeEscalation: false` + `capabilities.drop: [ALL]`。

### 4.4 外部数据库服务化

Pod 里写 `mysql-external:3306`，由 Service+Endpoints 解析到 `192.168.66.11`。**换库只改 Endpoints，不重建镜像。**

---

## 5. 实测结果

| 项目 | 结果 |
|---|---|
| API 镜像 | 455 MB，`USER 10001:10001` |
| Web 镜像 | 76.1 MB，`USER 101` |
| 后端构建 | 2m27s（首次，含依赖下载） |
| 前端构建 | 59s |
| 单元测试 | 164 个全部通过（容器内） |
| 部署形态 | API 2/2 + Web 2/2，跨 2 台 worker |
| 首页响应 | 1.4 ms（Nginx 直出） |
| 业务查询 | 183 ms（优化后，优化前约 12 s） |
| 附件 | 两台节点的 Pod 均能读取同一 NFS 文件 |
| 数据 | MySQL 8.0，28 张表，供应商 31 条 |
| 集群 Pod 总数 | 22 个（kube-system 13 + supplier 4 + monitoring 4 + devops 1） |
| 镜像仓库 | registry:2，TLS + htpasswd，推送/拉取均验证 |
| 监控抓取 | 6 个 target 全部 up |

> 均为功能验证的单次采样，**未做压测**，不代表并发能力。

---

## 6. 踩坑复盘（这部分比结果更有价值）

### 6.1 hostPath 导致「一台能下载、另一台 404」

多副本部署后，两台 Web Pod 落在不同节点。`hostPath` 是节点本地目录，node02 的 Pod 读不到 node01 上的文件。

**修复**：换成 NFS 静态 PV + `ReadWriteMany` PVC。**结论：多副本 + 有状态数据 = 必须 RWX 或对象存储。**

### 6.2 接口 504：定位到节点内存不足

现象：`/api/supplier/page` 返回 504。排查路径：

1. 绕过 Web，直接打 API Pod IP → 健康检查 200，但耗时 **4.7 s**；
2. 节点内存只有 1732 MB，上面挤了 2 个 JVM（各 `-Xmx512m`）+ 2 个 Nginx + kubelet + docker；
3. 判断为内存压力导致 GC 频繁，非代码问题。

修复：镜像分发到第二台 worker，堆降到 `-Xmx256m`，改为跨节点分布。**查询从 12 s 降到 183 ms。**

### 6.3 强制拓扑分布 + maxSurge>0 = 滚动死锁

把 `topologySpreadConstraints` 从 `ScheduleAnyway` 改成 `DoNotSchedule` 后，2 副本 / 2 节点 / `maxSurge: 1` 的滚动更新永远卡住 —— 第三个 Pod 没有合法节点可调度。

**结论**：副本数等于节点数时，要么用软约束，要么 `maxUnavailable: 1`。

### 6.4 备份恢复的「假成功」

`mysql --one-database 新库名` 导入备份，**退出码 0，恢复出 0 张表**。因为备份里含 `CREATE DATABASE` 和 `USE`，被整体跳过。

正确做法：

```bash
zcat backup.sql.gz | sed -e '/^CREATE DATABASE/d' -e '/^USE `db`;/d' | mysql 目标库
```

**只看退出码会误判，必须用表数量和关键行数验证。**

### 6.5 鉴权失败也返回 HTTP 200

项目用统一响应体，未登录时返回 `HTTP 200` + `{"code":401}`。导致：用状态码判断鉴权会得到假结论；`http_server_requests_seconds_count{status="200"}` 会把 401/403 都算成成功，**错误率告警失灵**。

### 6.6 集群重启后附加组件不自愈

重启虚拟机后 `coredns` 与 `calico-kube-controllers` 变成 `Error`，不会自动恢复。需要删 Pod 让控制器重建。**`kubectl get nodes` 全绿 ≠ CoreDNS 正常。**

---

## 7. 复现步骤

前置：3 台 Linux 节点已组成 K8s 集群；一台机器上有 MySQL 8.0（集群外）；一个 NFS 导出目录。

```bash
# 1. 构建镜像（在有 Docker 的节点上，源码目录）
docker build -t supplier-api:stage2 deploy/docker/api
docker build -t supplier-web:stage2 deploy/docker/web

# 2. 准备 Secret（不要在仓库里存真实值）
kubectl create namespace supplier
kubectl -n supplier create secret generic supplier-db \
  --from-literal=SPRING_DATASOURCE_URL='jdbc:mysql://mysql-external:3306/supplier_db?...' \
  --from-literal=SPRING_DATASOURCE_USERNAME='supplier' \
  --from-literal=SPRING_DATASOURCE_PASSWORD='<强密码>'

# 3. 部署
kubectl apply -f deploy/k8s/00-namespace.yaml
kubectl apply -f deploy/k8s/10-mysql-external.yaml   # 改地址后
kubectl apply -f deploy/k8s/15-storage.yaml          # 改 NFS 地址后
kubectl apply -f deploy/k8s/20-api.yaml
kubectl apply -f deploy/k8s/30-web.yaml

# 4. 验证
kubectl -n supplier rollout status deploy/supplier-api
kubectl -n supplier get pods -o wide
curl -o /dev/null -w '%{http_code}\n' http://<node-ip>:30080/
```

---

## 8. 组件的实际落地情况

| 项 | 状态 | 说明 |
|---|---|---|
| 私有镜像仓库 | **两套并存且均可用** | registry:2（192.168.66.11:5000，TLS+htpasswd，Jenkins 推送目标）；Harbor 2.15.5（192.168.66.13:443，node02）。Harbor 曾因 `harbor.yml` 数据库密码与 PG 初始化密码不一致导致 core 重启循环、token 全部 401，最终**重建数据库**修复（旧库备份在 `/data/harbor/database.bak-20261209_181402`，镜像层保留） |
| Harbor | **已部署可用** | Harbor 2.15.5 跑在 node02（`https://192.168.66.13`，TLS + 项目 `supplier`）。安装包从清华 github-release 镜像获取（GitHub 直连仅 2–3 KB/s）。曾因 `harbor.yml` 数据库密码与 PostgreSQL 初始化密码不一致导致 core 重启循环、token 全部 401，最终重建数据库修复 |
| Prometheus + Grafana | **已运行** | 6 个 target 全部 up：3 个 kubelet cAdvisor + 2 个 node-exporter + 自身 |
| Jenkins | **已运行并跑通流水线** | Freestyle 任务 `supplier-api-cd`：构建 → 推 registry:2 → `kubectl set image` → 等滚动；已连续构建 #3/#4 成功。容器挂载宿主 docker.sock 与 kubectl，未用 agent Pod（省内存） |
| metrics-server | 未安装 | 因此 `kubectl top` 不可用，HPA 也无法工作 |
| HPA / NetworkPolicy / PDB | 未编写 | 需要有 metrics-server 与 CNI 策略后再加 |
| 多 master / MySQL 主从 / NFS 高可用 | 未做 | 单点，实验环境取舍 |
