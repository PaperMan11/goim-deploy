# goim 单机压测方案（4C8G / Ubuntu 24.04）

> 适用对象：`goim-deploy/docker-compose.yml` 这套单机编排（12 个 goim 进程 + 2 个 business 进程 + 6 个中间件 + nginx）。
> 本文是**只出方案、不执行**的文档：所有命令和脚本骨架都待批准后按 §10 顺序执行。
> 所有"代码事实"均来自当前仓库源码，不按 go-zero 通用架构推测；引用位置见各节 file 链接。

---

## 0. 结论先行

| 项目 | 预估（4C8G 单机、全部容器同机） | 依据 |
|---|---|---|
| 空闲长连接 | **稳态 3k–5k**；5k–7k 属红线区；>8k 不建议尝试 | msggateway 容器 `mem_limit 512m` ÷ 每连接 30–80KB ≈ 8.5k 理论毛上限，无余量 |
| 单聊消息 TPS（含 ack） | **200–400 TPS**，ack P99 500ms–1s | 每条消息 = 5 次 RPC + 3 次 Mongo 写 + 2 次 Redis + 1 次单分区 Kafka 投递 + 1 次消费 + 1 次网关 gRPC |
| 群聊（100 人） | **20–50 条/秒** | 推送侧按成员数扇出：成员查询 + N 次在线状态查询 + N 次网关推送 |
| 离线消息拉取 | **200–500 QPS**（每次 100 条） | `im_messages` 按 `doc_id` 顺序读整文档 |
| 第一个倒下的组件 | **MongoDB**（其次 Kafka 单分区、再其次 msggateway 内存） | Mongo 单实例 + WiredTiger cache 0.5G，消息文档"读改写整数组" |

这些数字是**待验证的假设**，§5 的阶梯策略就是用来把它们变成实测结论；§7 的观测面用来在数字之外说清"为什么倒在这一环"。

---

## 1. 代码事实核对（决定压测怎么打）

### 1.1 WebSocket 握手与鉴权

握手参数是 query string，全部字段见 [conn_context.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/internal/conn_context.go#L35-L46)：

| 参数 | 必填 | 压测时的取值 |
|---|---|---|
| `userID` | 是 | 合成用户，必须与 token 里的 userID 一致 |
| `token` | 是 | 预生成 JWT（见 §4.6） |
| `platformID` | 是 | 必须与 token 里的 platformID 一致；建议统一 `5`（Web） |
| `deviceID` | 否 | 建议每连接唯一，`lt-dev-<i>` |
| `sendResponse` | 否 | `true`（握手/连接级错误以 JSON 回写） |
| `isBackground` | 否 | `false` |
| `operationID` | 否 | 不传则服务端补 `msggateway:<uuid>` |
| `compression` | 否 | `none`（测压缩时再切 `gzip`/`zlib`） |
| `sdkType` | 否 | **不要用 `go`**：服务端只注册了 `normal`（JSON），其它值回退 JSON；见 [encoder.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/internal/encoder/encoder.go#L16-L21) |
| `sdkVersion` | 否 | `loadtest` |

鉴权链路（[ws_server.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/internal/ws_server.go#L215-L239)）：

1. `EnableAuth=true`（部署配置已开）时调用 auth.rpc `ParseToken`；
2. `ParseToken` **只校验 JWT 签名与过期**，不查 Redis（[parse_token.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-rpc/auth/internal/logic/parse_token.go#L29-L53)）；
3. token 里的 `userID`、`platformID` 必须与握手参数完全一致，否则拒绝。

> 对压测的意义：token 可以**离线批量预生成并复用**，断开重连不需要重新签发。连接断开时网关会调 `KickTokens` 删除 token 记录（[ws_server.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/internal/ws_server.go#L320-L328)），但那只影响 `GetUserToken` 的登录策略计数，不影响 `ParseToken` 校验——所以"重连风暴"场景可以直接用同一批 token。

### 1.2 心跳与保活（**与配置文件不一致，必须按实测值压**）

[ws_connection.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/internal/ws_connection.go#L23-L27) 用的是**硬编码常量**：

```go
writeWait  = 10 * time.Second
pongWait   = 60 * time.Second
pingPeriod = (pongWait * 9) / 10   // = 54s
```

而 `WsServerConf` 里的 `WriteWait/PongWait/PingPeriod`（部署配置写的 `5`）**没有被读写泵使用**；只有 `MaxMsgSize` 生效（[ws_connection.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/internal/ws_connection.go#L79-L90)）。

实际行为：

- 服务端每 **54s** 发一次 Ping；
- 服务端读超时 **60s**，只有收到 Pong 或任何入站帧才续期；
- 因此压测客户端的读循环**必须常驻**（gorilla 只有在 `ReadMessage` 期间才会自动回 Pong），否则 60s 后被服务端踢掉——这是"长连接保活"场景最常见的假失败。
- 另有一条**业务心跳**：每 `StatusHeartbeatSeconds`（默认 30s）把本网关存活连接批量回写在线状态，批量 200 条（[ws_server.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/internal/ws_server.go#L58-L175)）。它直接决定"纯挂机"场景的 MongoDB/Redis 压力。

### 1.3 建连/断连的隐式副作用（压测成本估算的关键）

| 时机 | 副作用 | 打到哪 |
|---|---|---|
| 建连 | auth.rpc `ParseToken` | auth-rpc（纯 CPU） |
| 建连 | user.rpc `SetUserOnlineStatus`（**每连接 1 次**，非批量） | user-rpc → **Mongo 写 `im_user_status`** + Redis `ZADD goim:mongo:user:status:z:<uid>` + `SADD goim:mongo:user:online:set` |
| 建连 | webhook `user_online` 事件入队 | 仅入内存队列（[dispatcher.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/webhooks/dispatcher.go#L233-L254)），队列满报错 |
| 断连 | auth.rpc `KickTokens` + user.rpc `SetUserOnlineStatus(offline)` + webhook `user_offline` | 同上，另加一次 Redis `DEL` |
| 建连 | 登录策略校验（worker pool，1024 队列） | 网关内存，见 [conn_manager.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/internal/conn_manager.go#L111-L166) |

> 结论：**"连接建立速率"本身就是一个独立压测项**，不是"连接数"的附属品。10k 连接一次性建立 = 10k 次 RPC + 10k 次 Mongo 写 + 30k 次 Redis 写，会瞬时打爆 Mongo。

部署配置的登录策略：`allow_multi`，`MaxConnPerUser=10`，`MaxConnPerUserPerPlatform=3`。**一个用户最多同平台 3 条连接**，第 4 条会被踢（[conn_manager.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/internal/conn_manager.go#L282-L322)）。压测按"一用户一连接"设计。

### 1.4 单聊发消息完整链路（1003）

```
压测客户端 (1003, sdkws.MsgData)
  → im-msggateway: 解压/反序列化 → msg.rpc SendMsg
      → requireSelfOrAdmin（metadata opUserID 必须 == sendID）
      → validateSendMsg（SendMsgNeedRelationVerify=false，直接放行）
      → isRecvMsgAllowed  → user.rpc GetGlobalRecvMessageOpt + conv.rpc GetConversation
      → commitUserMsgSync:
          1) Redis Lua 分配 seq（key goim:msg:seq:<convID>，池 1000）
          2) Mongo im_messages Insert（doc_id = convID:seq/100，聚合管道 $set 单槽位，upsert）
          3) seq==1 时建会话（conv.rpc）
          4) im_seq_conversations SetConversationMaxSeq（Mongo）
          5) im_seq_users SetUserReadSeq（Mongo，发送者已读水位）
          6) 投递 msg-push-topic（key = conversationID）
      → 返回 ack：sdkws.UserSendMsgResp{serverMsgID, clientMsgID, sendTime, seq, conversationID}
  === 以上同步完成才回 ack（写通）===
Kafka msg-push-topic(1 分区)
  → im-push consumePushMsg
      → user.rpc GetUserStatus（Redis ZSET 逐用户 ZRANGE，miss 才回源 Mongo）
      → gateway gRPC SuperGroupOnlineBatchPushOneMsg
          → worker pool（NumCPU 个 worker，1024 队列）逐用户逐连接 SendResponse
          → WS 帧 2001（sdkws.PushMessages）
```

代码：[message_logic.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-rpc/msg/internal/logic/message_logic.go#L148-L215)（同步提交）、[seq_allocator.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/storage/redis/allocator/seq_allocator.go#L135-L196)（seq）、[handler.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-push/internal/handler.go#L31-L165)（推送扇出）、[hub_server.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/internal/hub_server.go#L160-L223)（网关批量推）。

**每条单聊消息的成本**：5 次 RPC（msg/user/conv + 网关 + auth 无关）+ 3 次 Mongo 写 + 2 次 Redis + 1 次 Kafka produce + 1 次 consume + 1 次 gRPC push + 1 次 WS 写。这就是为什么单机 TPS 只能到几百。

### 1.5 群聊链路（读扩散）

- 群消息 `sessionType=3`（ReadGroupChatType），**不写成员收件箱**，只写群会话 `sg_<groupID>` 一份（[conversation.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/msgprocessor/conversation.go#L17-L31)）；
- 发送路径与单聊同构（同样同步落库 + seq），**差异全在推送侧**：im-push 先 `group.rpc GetGroupMemberUserIDs`，过滤发送者（除非 `senderSync`），再对 **N 个成员**逐个查在线状态、逐个推网关（[handler.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-push/internal/handler.go#L63-L96)）。

> 群规模的产出是**扇出成本**，不是"更快的 TPS"。500 人群的一条消息 ≈ 500 次在线状态查 + 最多 500 次网关推送任务。群聊必须按 10 / 100 / 500 三档分别建场景。

### 1.6 离线消息拉取

- `1001` → `msg.rpc GetMaxSeq`；`1002` → `PullMessageBySeqs`（[message_logic.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-rpc/msg/internal/logic/message_logic.go#L477-L568)）；
- 先读 `im_seq_users` 与 `im_seq_conversations` 取有效区间，再按 `doc_id` 区间扫 `im_messages`；
- 消息文档是**100 条一桶**（`SingleGocMsgNum=100`，[message.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/storage/model/message.go#L8-L47)），一次拉 100 条 ≈ 读 1–2 个文档。

> 拉取是"每用户各自扫文档"，缓存命中率取决于 `goim:mongo:msg:seq:*`（TTL 10min）。冷缓存拉取才是真实压力。

### 1.7 Redis 存储结构（压测时要盯的 key）

前缀统一 `goim:`（[key_prefix.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/storage/redis/key_prefix.go#L9)）：

| 用途 | Key 模式 | 类型 | 说明 |
|---|---|---|---|
| 在线状态（按用户） | `goim:mongo:user:status:z:<userID>` | ZSET | member=平台名，score=最后心跳毫秒；TTL 90s（±10% 抖动） |
| 在线状态空标记 | `goim:mongo:user:status:zn:<userID>` | STRING | 防击穿，TTL 15s |
| 全局在线集合 | `goim:mongo:user:online:set` | SET | 任一平台在线即加入 |
| 在线状态订阅 | `goim:mongo:user:status:subscribers:<uid>` | SET | 2005 订阅关系 |
| 消息 seq 分配 | `goim:msg:seq:<conversationID>` | HASH（Lua 维护 curr/last） | 池 1000，耗尽回源 Mongo 扩池 |
| 消息缓存 | `goim:mongo:msg:seq:<convID>:<seq>`、`:latest:`、`:maxseq:` | STRING | TTL 10min |
| Token | auth token store（`GetUserTokens`） | — | 每用户一 token；压测会写入 1.2×连接数 条 |

代码：[cached_user_status.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/storage/mongo/user/cached_user_status.go#L134-L194)、[constant.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/storage/mongo/user/constant.go#L21-L113)、[msg constant.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/storage/mongo/msg/constant.go#L9-L46)。

> **风险点**：Redis 限额 `mem_limit 320m` / `maxmemory 192mb` / `allkeys-lru`。LRU 会**逐出 seq 分配 key**，导致分配器走"回源 Mongo + 加锁重建池"，表现为发消息长尾抖动；也会逐出在线状态 ZSET，导致推送判定"离线"从而漏推。§7 要求专门看 `evicted_keys`。

### 1.8 MongoDB 集合与索引

| 集合 | 内容 | 索引/结构 |
|---|---|---|
| `im_messages` | 消息，**按会话分桶**：`doc_id = <convID>:<(seq-1)/100>`，`msgs` 数组 100 槽位 | 唯一索引 `uniq_client_msg_id`（`msgs.msg.client_msg_id`，partial filter 非空），启动时自动创建（[msg.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/storage/mongo/msg/msg.go#L100-L108)） |
| `im_seq_conversations` | 会话 min/max seq | — |
| `im_seq_users` | 用户维 min/max/read seq | — |
| `im_user_status` | 在线状态快照（带 `expire_at` TTL） | 网关 30s 心跳续期，租约 10min |
| `im_conversations` / `im_conversation_latest_msgs` | 会话与末条消息 | — |
| `im_groups` / `im_group_members` | 群与成员（群聊扇出的数据源） | — |

集合名常量见 [constants.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/storage/model/constants.go#L3-L33)。

> **写放大**：`Insert` 是"聚合管道 upsert + `$set` 到第 N 个槽位"，即整文档读改写。一个接近写满的桶文档约 100 条 × 0.5–2KB = 50–200KB，每次插入都要搬一次。**这是单机 Mongo 最先撑不住的根本原因**，也是压测必须观察 doc 大小与 WiredTiger cache 命中率的原因。

### 1.9 部署侧事实（决定天花板）

- `msggateway`：`mem_limit 512m`、`cpus 1.0`、`MaxConns 20000`、`MaxMsgSize 262144`；
- `msg-rpc`/其它 RPC：`mem_limit 160m`、`cpus 0.25`；`msg-rpc` 只给 0.25 核，**同步落库路径最容易在这里排队**；
- Kafka：**单节点 KRaft、`KAFKA_NUM_PARTITIONS=1`、4 个 topic 都是 1 分区 1 副本**；`im-push` 的 `PushConsumer` 是 `Consumers:1 / Processors:4 / KeySharding:true`（[im-push.yaml.tpl](file:///c:/Users/Administrator/Desktop/goim-all/goim-deploy/goim/config/im-push.yaml.tpl#L25-L35)）→ **推送吞吐被单分区串行卡死**；
- Mongo：`mem_limit 1200m`、`--wiredTigerCacheSizeGB 0.5`；
- Redis：`maxmemory 192mb`、`allkeys-lru`；
- 资源合计与拆分建议见 `../采购与部署建议.md` §2、§4.3。

---

## 2. 压测目标与指标体系

### 2.1 指标定义与采集方式

| # | 指标 | 精确定义 | 采集方式 | 通过线（建议） |
|---|---|---|---|---|
| M1 | 并发连接数 | 任一时刻服务端 `connManager.Count()`，等价 Prometheus `websocket_active_connections` | 服务端 `/metrics` 抓取 + 服务端日志/接口交叉验证 | 目标值下无掉线、无 OOM |
| M2 | 连接建立成功率/速率 | 成功 Upgrade 数 ÷ 尝试数；单位 连接/秒 | 压测客户端统计（Dial 成功 + 收到首帧/或 HTTP 101） | ≥ 99%，速率满足目标 |
| M3 | 连接存活率（15min） | 稳定后第 15 分钟存活连接 ÷ 加载连接 | 客户端自计数 + `websocket_disconnections_total` 增量 | ≥ 99.5% |
| M4 | 消息 TPS | 成功 ack 的 1003 请求数 ÷ 时间（**ack 成功才算**） | 客户端统计 ack 的 `errCode==0` | 达到阶梯目标 |
| M5 | ack 延迟 P50/P95/P99 | 发出 1003 → 收到同 `msgIncr` 的 ack（同机单调时钟） | 客户端 HDR 直方图，输出分位 | P99 ≤ 1000ms |
| M6 | 端到端延迟 P50/P95/P99 | 发送方发 1003 → 接收方收到 2001 | 客户端埋点（**同机 A/B 用户**避免对时误差；跨机须 chrony 校时并记录 offset） | P99 ≤ 1500ms |
| M7 | 推送触达率 | 接收方去重后收到的 (convID, seq) 数 ÷ 发送方 ack 成功数 | 客户端埋点集合求交；**仅在"接收方全程在线"场景有效** | ≥ 99% |
| M8 | 最终一致率 | 拉取补偿后（1002）补齐的 seq 数 ÷ 缺口数 | 客户端：收到推送后按 seq 检测缺口，触发 1002，统计补齐 | ≥ 99.9% |
| M9 | 消息丢失率 | `1 − M7`（推送层），与 `1 − M8`（补偿后）分开报 | 同上 | 推送层允许 <1%，最终一致必须 ~100% |
| M10 | 错误率 | 非 0 errCode + 超时 + 断连 ÷ 总请求 | 客户端按 errCode 分类统计（区分 90002 存储错误/超时/熔断） | ≤ 1% |
| M11 | 长连接稳定性 | 连接存活率 + 服务端内存/goroutine/fd 曲线是否随时间发散 | `websocket_active_connections`、`go_goroutines`、容器内存、`ss -s` | 30min 无发散 |
| M12 | 资源水位 | 各容器 CPU/内存、宿主 CPU/内存/磁盘 IO、网络 | `docker stats`、`node_exporter` | 宿主 CPU < 70%，内存 < 85% |

> **三个延迟必须分开报**：ack 延迟（同步落库）+ 推送延迟（Kafka/扇出）+ 端到端。混在一起会得出"系统很慢"但无法定位的结论。

### 2.2 指标之间的恒等式校验

用 Little's Law 校验压测客户端自身是否可信：

```
在途请求数 = 到达率(TPS) × 平均延迟
```

若客户端 `并发协程数 × 单协程串行请求数` 小于该值，说明**客户端在限流**，测到的是压测机上界而非服务端上界（§8 专门讲识别方法）。

---

## 3. 需要重点压的链路（场景矩阵）

| 编号 | 场景 | 入口 | 关键变量 | 目的 |
|---|---|---|---|---|
| S0 | 基线空载 | — | 10min 空转 | 拿到所有指标的空载底噪与资源水位 |
| S1 | 长连接建立 | WS `/ws` | 建连速率（100/s → 500/s）、总连接数 | 找"建连风暴"对 Mongo/Redis 的冲击拐点 |
| S2 | 长连接保活 | WS 空闲 | 连接数、持续时长 ≥ 30min | 验证 54s Ping/60s 读超时是否导致静默掉线；观察状态心跳负载 |
| S3 | 登录鉴权 | HTTP `/api/v1/auth/*`、auth.rpc | QPS | 单独隔离鉴权成本（JWT 签发/解析 + token store 写入） |
| S4 | 单聊 | WS 1003 | TPS、用户对数（1 对 1 / 随机配对） | 主 TPS 指标与拐点 |
| S5 | 群聊 | WS 1003（sessionType=3） | 群规模 10 / 100 / 500、群数量 | 量化扇出成本与推送侧容量 |
| S6 | 离线消息拉取 | WS 1001 + 1002 | 每用户会话数、拉取条数（100/次）、冷/热缓存 | Mongo 读路径容量 |
| S7 | 文件上传 | HTTP `/api/v1/third/*` + 直传 RustFS | 文件大小（1MB/8MB）、并发数 | 预签名 + 对象存储吞吐（不经过业务进程数据面） |
| S8 | 断连/重连风暴 | WS | 同时断开比例（10%/50%/100%） | 断连副作用（KickTokens + 下线状态）是否拖垮 Mongo |
| S9 | 慢客户端 | WS | 不读帧/低读速率的连接占比 | 验证 `sendCh` 256 满后的推送超时与背压行为 |

**建议执行顺序**：S0 → S3 → S1 → S2 → S4 → S6 → S5 → S9 → S8。S8/S9 放最后，因为它们会污染前面的数据。

每档群规模单独建群：`sg_` 会话一旦建立，`im_group_members` 的规模直接决定扇出量，**不可复用同一批群做不同规模**。

---

## 4. 工具选型

### 4.1 分工

| 协议层 | 工具 | 理由 |
|---|---|---|
| gRPC（7 个 RPC 的独立容量） | **ghz** | 原生 gRPC benchmark，支持 proto + metadata，能直接打 `openim.msg.msg/SendMsg` 等 |
| HTTP（im-api / business） | **k6**（主）+ **vegeta**（补充） | k6 场景化、可编排阶梯；vegeta 适合恒定速率与长稳压测 |
| WebSocket 长连接 | **自写 Go 压测客户端** | 见 4.2 |

### 4.2 为什么不能只用一个工具

1. **ghz 不会说 WebSocket**：goim 的主链路（1003→2001）只在 WS 上，gRPC 只能验证 msg-rpc 单点容量，验证不了网关、推送、连接管理。
2. **k6 的 WS 支持不适配这套协议**：报文是 `Request` JSON 信封 + `data` 为 **Base64 的 protobuf**，需要按 `msgIncr` 做请求-响应配对、要按 seq 检测缺口、要处理服务端 54s Ping，并且要在**单进程内测端到端延迟**（跨进程对时会引入误差）。用 k6 的 JS 实现这些等于重写一遍客户端，且单 goroutine 模型的连接密度远低于 Go。
3. **没有单一工具能同时给出"连接数曲线 + ack 延迟分位 + 端到端触达率"**：这三者必须在同一个进程内共享时钟与状态。所以 WS 客户端只能自写。
4. **ghz/k6 都不产生可对账的 uid/seq 账本**，M7/M8/M9 这类"丢没丢"的指标必须由自写客户端维护 `(convID, seq)` 集合。

### 4.3 WS 压测客户端复用什么

| 复用对象 | 位置 | 用途 |
|---|---|---|
| **协议数据结构** | `goim/pkg/protocol/sdkws`（`MsgData`、`UserSendMsgResp`、`PullMessageBySeqsReq`…） | 直接 `proto.Marshal/Unmarshal`，不要手写 JSON |
| **报文信封** | [types.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/internal/types.go#L5-L47) 的 `Request`/`Response` | 字段逐字对齐（`internal` 包不可导入，需本地复制结构体） |
| **指令码** | [protocol.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/internal/protocol.go#L9-L36) | 同样需本地复制常量（1001/1002/1003/2001/2003） |
| **连接示例** | [wsclient.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/test/wsclient/wsclient.go) | 现成的握手 URL 拼装与读循环，改造成并发版即可 |
| **SDK 传输层（可选）** | `goim-sdk-core/pkg/transport`（`NewWSClient`、encoder、compressor、router） | 若要测"SDK 真实行为"（重连、补洞、本地存储），直接用它，但连接密度会显著低于裸客户端 |
| WebSocket 库 | `github.com/gorilla/websocket` | 与服务端同库，行为一致 |

**建议**：压测客户端用"裸 gorilla + sdkws protobuf"，只抄 `wsclient.go` 的握手与读循环；不引 `goim-sdk-core`（它有 sqlite/本地存储，会污染客户端 CPU 与磁盘）。

### 4.4 ghz 命令（打 msg.rpc）

`Mode: pro` 下 zrpc **不注册 gRPC reflection**（[main.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-msggateway/cmd/main.go#L46-L56) 仅 dev/test 注册），所以必须传 proto 与 import 路径：

```bash
ghz --insecure \
  --proto ./pkg/protocol/msg/msg.proto \
  -i ./pkg/protocol \
  --call openim.msg.msg/SendMsg \
  -d '{"msgData":{
        "sendID":"lt_user_000001","recvID":"lt_user_000002",
        "clientMsgID":"ghz-{{.RequestNumber}}","senderPlatformID":5,
        "sessionType":1,"msgFrom":100,"contentType":101,
        "content":"{\"text\":\"load\",\"atUsers\":[]}",
        "options":{"history":true,"persistent":true,"offlinePush":true,
                   "unreadCount":false,"conversationUpdate":true,"senderSync":true}}}' \
  --metadata '{"operationID":"lt-ghz","opUserID":"lt_user_000001","platform":"Web"}' \
  -c 50 -q 200 -z 60s \
  127.0.0.1:18040
```

要点（均已核对代码）：

- `opUserID` 必须等于 `msgData.sendID`，否则 [requireSelfOrAdmin](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-rpc/msg/internal/logic/logic.go#L33-L45) 直接 1002；
- metadata 的 key 字面量是 `operationID` / `opUserID` / `platform` / `token`（[system.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/protocol/constant/system.go#L22-L26)）；
- 走 ghz 时**没有 WS 连接也没有推送**，所以它测的是"落库 + seq + Kafka 投递"这一段，正好可以与 WS 场景做差集定位。

### 4.5 k6 命令（打 im-api）

im-api 所有路由都要求 `operationID` 头；除 `get_admin_token`、`parse_token` 外还要求 `token` 头（[auth.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/im-api/internal/middlewares/auth.go#L12-L48)）。

```bash
k6 run -e BASE=https://<域名> -e TOKENS=./tokens.txt ./k6/api_read.js
```

### 4.6 Token 预生成（所有工具共用）

```bash
# 0) 前置：im_users 里必须已有一个"IM 管理员"用户（.env 的 IM_ADMIN_USER_ID），
#    GetAdminToken 会用 user-rpc IsIMAdmin 校验它；压测库里先把这个用户造好。

# 1) 管理员 token：白名单接口，不需要 op token（但仍要 operationID 头）
curl -s -X POST https://<域名>/api/v1/auth/get_admin_token \
  -H 'Content-Type: application/json' -H 'operationID: lt-init' \
  -d '{"secret":"'"$ADMIN_SECRET"'","userID":"'"$IM_ADMIN_USER_ID"'"}' \
  | jq -r '.data.token' > admin.token

# 2) 批量用户 token：生成 1.2 × 目标连接数（留重连余量），落盘 tokens.txt
#    每行：userID<TAB>platformID<TAB>token
#    目标用户 platformID 不能是 10（Admin），GetUserToken 会直接拒绝
```

> 用 `GetUserToken` 造 token 时注意 `LoginStrategy=allow_multi` 会在 Redis 里维护"每用户 token 列表"（`MaxConnPerUser=10`），**同一 userID 反复签发会触发旧 token 失效**，所以"一个 userID 只签一次"，重连复用同一 token（§1.1 已说明 `ParseToken` 不查 Redis）。
> 返回体是统一信封 `{code,msg,data}`（[response.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/apiresp/response.go#L12-L19)），`code != 0` 时 `data` 为空，批量脚本要按 code 判成功而不是只看 HTTP 200。

---

## 5. 压测环境规划

### 5.1 为什么压测机必须与被压机分离

1. **抢 CPU/内存**：被测机是 4C8G 跑 21 个容器，压测客户端本身要消耗 1–3 核；同机跑等于把压测机变成第一个瓶颈，且无法归因。
2. **网络栈被压测机污染**：本机回环 RTT ≈ 0，会系统性**低估**延迟；同时压测机的 fd/端口/软中断与业务进程争抢，`listen` backlog 与 conntrack 共享同一张表。
3. **端口与 conntrack 冲突**：8k 连接 = 8k 条 conntrack + 8k 个客户端临时端口，与被测机自身的对外连接混在同一张表里，谁先打满说不清。
4. **观测失真**：`docker stats`、宿主 `iostat`、`ss -s` 都包含压测机负载，导致"到底是谁在吃 CPU"无法回答。
5. **故障连坐**：压测打崩被测机（OOM Kill）时会连带杀掉同机的压测进程，现场丢失。

> 唯一例外：**调度编排**（采集数据、切档、停压）可以在被测机上跑轻量脚本，但真正的施压进程必须在另一台机器。

### 5.2 压测机规格与数量估算

| 用途 | 规格 | 数量 | 依据 |
|---|---|---|---|
| WS 连接施压 | 4C8G | 1 | 每连接 ≈ 2 goroutine + 1KB 读写缓冲 + 账本 map，8k 连接约 300–600MB、1.5–2.5 核 |
| WS 消息施压 | 4C8G | 1 | 400 TPS × (protobuf + json + 分位统计 + 2001 解析) ≈ 2–3 核 |
| gRPC/HTTP 施压 | 2C4G | 1 | ghz/k6 自身开销 |
| **合计（推荐）** | — | **3 台** | 三类施压不要混跑，否则无法归因 |
| 最低可行 | 8C16G | 1 台，分阶段只跑一类 | 两个 4C8G 就够覆盖本文所有阶梯 |

**源 IP 数量**：同源 IP 到同 `dstIP:port` 受 5 元组限制，临时端口 1024–65535 ≈ 6.4w，**裸上限约 2.8w 连接/源 IP**（受 `ip_local_port_range` 与 TIME_WAIT 影响）。本文目标 ≤ 8k，单 IP 足够；若要上 2w 连接，需 2–3 个源 IP。

### 5.3 需要放开的端口

默认编排只在 nginx 暴露 80/443，`docker-compose.ops.yml` 只把中间件绑到 `127.0.0.1`（远端的压测机够不到）。需要一份**只用于压测窗口**的叠加文件：

```yaml
# goim-deploy/docker-compose.loadtest.yml（仅压测窗口使用，压测后删除）
# 用法：docker compose -f docker-compose.yml -f docker-compose.loadtest.yml up -d
# 安全前提：云安全组只允许压测机内网 IP 访问以下端口；LOADGEN_BIND 绑内网网卡，不要写 0.0.0.0。
services:
  nginx:
    ports: ["443:443", "80:80"]                                # 端到端场景（含 TLS/反代）

  msggateway:                                                  # WS 直连 + 指标
    ports:
      - "${LOADGEN_BIND:-192.168.241.132}:50001:50001"
      - "${LOADGEN_BIND:-192.168.241.132}:11030:11030"

  im-api:                                                      # HTTP 直连 + 指标
    ports:
      - "${LOADGEN_BIND:-192.168.241.132}:18880:18880"
      - "${LOADGEN_BIND:-192.168.241.132}:11010:11010"

  msg-rpc:                                                     # ghz + 指标
    ports:
      - "${LOADGEN_BIND:-192.168.241.132}:18040:18040"
      - "${LOADGEN_BIND:-192.168.241.132}:28040:28040"

  user-rpc:                                                    # ghz（在线状态）+ 指标
    ports:
      - "${LOADGEN_BIND:-192.168.241.132}:18060:18060"
      - "${LOADGEN_BIND:-192.168.241.132}:28060:28060"

  auth-rpc:                                                    # ghz（鉴权）
    ports: ["${LOADGEN_BIND:-192.168.241.132}:18010:18010"]

  msgtransfer:
    ports: ["${LOADGEN_BIND:-192.168.241.132}:11040:11040"]

  push:
    ports: ["${LOADGEN_BIND:-192.168.241.132}:11050:11050"]

  # 更推荐：不发布指标端口，只让临时 Prometheus 直接抓 docker 网络内的容器
  prometheus:
    image: prom/prometheus:latest
    networks: [goim]
    mem_limit: 256m
    volumes: ["./loadtest/prometheus.yml:/etc/prometheus/prometheus.yml:ro"]
    command: ["--config.file=/etc/prometheus/prometheus.yml",
              "--storage.tsdb.retention.time=6h"]
```

> 注意：同一个 service 只能出现一次，`ports` 要合并成一个列表（上例已合并）。
> 若用 `prometheus` 抓容器网络，则上面所有 `110xx/280xx` 映射都可以删掉，压测机只需拿 ghz/k6 的结果 + 事后 `docker stats` 快照。

**端口清单**：443/80（端到端）、50001（WS）、18880（API）、18010/18040/18060（gRPC）、11010/11030/11040/11050、28010–28070（指标）。

### 5.4 内核参数与 fd

**被测机**（`scripts/host-tuning.sh` 已覆盖大部分，压测前补 conntrack）：

```bash
sudo bash scripts/host-tuning.sh            # somaxconn / syn_backlog / file-max / nofile / max_map_count
# Docker 端口发布走 conntrack，5k+ 连接会撞表
echo 'net.netfilter.nf_conntrack_max = 262144' | sudo tee -a /etc/sysctl.d/99-goim.conf
echo 'net.netfilter.nf_conntrack_tcp_timeout_established = 600' | sudo tee -a /etc/sysctl.d/99-goim.conf
sudo sysctl --system
cat /proc/sys/net/netfilter/nf_conntrack_count   # 压测中持续监控，逼近 nf_conntrack_max 即到顶
```

> 注意：`nofile` 的修改对**新登录会话**生效；容器内进程用的是 Docker 守护进程继承的限制 + `ulimits`。网关连接上限 20000 时，容器需要 `nofile ≥ 40960`，建议给 `msggateway` 加 `ulimits: { nofile: { soft: 65535, hard: 65535 } }`，并在压测前用 `docker exec msggateway sh -c 'ls /proc/1/limits'` 核对。

**压测机**：

```bash
cat | sudo tee /etc/sysctl.d/99-loadgen.conf <<'EOF'
fs.file-max = 2000000
net.ipv4.ip_local_port_range = 1024 65535
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.netfilter.nf_conntrack_max = 524288
EOF
sudo sysctl --system
ulimit -n 1048576   # 或写 /etc/security/limits.d/99-loadgen.conf，重登录生效
```

### 5.5 数据准备

| 数据 | 规模 | 造法 |
|---|---|---|
| 用户 | `1.2 × 目标连接数`（8k 连接 → 10k 用户） | 直接插入 `im_users`（压测库）；或走 business 注册接口 |
| Token | 同上 | §4.6，落盘 `tokens.txt` |
| 单聊关系 | 不需要 | `SendMsgNeedRelationVerify=false`（已核对 [msg.yaml.tpl](file:///c:/Users/Administrator/Desktop/goim-all/goim-deploy/goim/config/msg-rpc.yaml.tpl#L50)） |
| 群 | 3 档：10 人 × 200 群、100 人 × 50 群、500 人 × 10 群 | `POST /api/v1/group/create_group` + `invite_user_to_group`；body 见 `goim/docs/openapi.json` |
| 群成员 | 与上述规模匹配（成员必须是真实存在的 userID，推送侧要按用户查在线状态） | 同上传 |
| 历史消息 | 每个被测会话预置 1000 条（覆盖 10 个桶文档） | `msg.rpc AddMsgs` 批量灌（内部接口无鉴权，按会话一次 100 条，避免触发 1003 的逐条成本） |
| 对象存储 | 1MB / 8MB 各 10 个样本文件 + bucket 已建 | `rustfs-init` 已完成；直传用预签名 URL |
| 压测库隔离 | **独立 database `goim_lt`** | 复制 `docker-compose.yml` 为 `docker-compose.lt.yml`，`MONGO_URI` 指向 `goim_lt`，`name: goim-lt`，`DATA_DIR=./data-lt` |

> 强烈建议**整机快照 + 独立 compose project + 独立数据目录**，而不是在生产库上"用测试 userID 前缀区分"。原因：`im_user_status`/`im_seq_*`/`im_messages` 都按真实 ID 建文档，前缀区分救不了索引膨胀与 TTL 清扫成本。

---

## 6. 阶梯策略

### 6.1 通用规则

- **每级 = 升温 60s + 稳压 240s + 观察 60s**，共 6 分钟；
- 升降档之间保留 **2 分钟静默**（让 Kafka lag 与队列排空），否则会把上一级的积压算到下一级头上；
- 每级开始/结束各打一次**快照**（指标 + 资源 + 队列深度 + 容器状态）；
- **单变量原则**：一次只动一个维度（连接数 / TPS / 群规模 / 文件大小）。

### 6.2 连接阶梯（S1/S2）

| 级别 | 连接数 | 建连速率 | 持续时间 | 说明 |
|---|---|---|---|---|
| L1 | 500 | 100/s | 6min | 冒烟，验证握手/心跳/统计正确 |
| L2 | 1000 | 200/s | 6min | 建立基线 |
| L3 | 2000 | 200/s | 6min | |
| L4 | 3000 | 300/s | 10min | |
| L5 | 5000 | 300/s | 15min | **预期达标线**，必跑满 15min 看内存是否发散 |
| L6 | 7000 | 350/s | 10min | 红线区，重点看容器内存与 conntrack |
| L7 | 10000 | 400/s | 10min | 谨慎；只作为"确认失败点"的一级 |

**该级通过条件（全部满足）**：

1. 建连成功率 ≥ 99%；
2. 15min 存活率 ≥ 99.5%（L1–L4 可缩短到 6min）；
3. `msggateway` 容器内存 < `mem_limit` 的 80%（即 < 410MB），且最后 5min 斜率 < 5MB/min；
4. 宿主 CPU < 70%、可用内存 > 800MB、`nf_conntrack_count` < 60% 上限；
5. 无容器重启（`docker ps` 的 RestartCount 不变）、无 OOM Kill（`dmesg | grep -i oom`）；
6. Mongo 无持续慢查询、Redis `evicted_keys` 增速为 0（或可解释）。

**判定失败后**：不要重试同一级，直接记录为"上限 = 上一级"，并按 §8 的对照表定性。

### 6.3 消息阶梯（S4 单聊）

固定连接数（取连接阶梯的达标值，例如 3000），只递增 TPS：

| 级别 | TPS | 发送用户数 | 每用户速率 | 持续 |
|---|---|---|---|---|
| M1 | 50 | 500 | 0.1/s | 5min |
| M2 | 100 | 500 | 0.2/s | 5min |
| M3 | 200 | 1000 | 0.2/s | 6min |
| M4 | 400 | 1000 | 0.4/s | 6min |
| M5 | 600 | 1500 | 0.4/s | 6min |
| M6 | 800 | 2000 | 0.4/s | 6min |

**通过条件**：

1. ack 成功率 ≥ 99%，**按 errCode 分类**统计（见 §9.3，熔断与 shed 要单独标）；
2. ack P99 ≤ 1000ms、P95 ≤ 300ms；
3. 端到端 P99 ≤ 1500ms（同机 A/B）；
4. 推送触达率 ≥ 99%、最终一致率 ≥ 99.9%；
5. Kafka `msg-push-topic` lag 在稳压期最后 60s **不增长**（允许有值，不允许斜率 > 0）；
6. Mongo 慢查询（> 100ms）< 1/秒，WiredTiger cache 命中率 > 95%（`db.serverStatus().wiredTiger.cache`）；
7. `msg-rpc` 容器 CPU < 80%（它只有 0.25 核配额，最先撞顶）。

### 6.4 群聊阶梯（S5）

固定 TPS（取单聊的 1/4），只变群规模：

| 级别 | 群规模 | 群数量 | 消息速率 | 观察重点 |
|---|---|---|---|---|
| G1 | 10 | 200 | 50 条/s | 基线扇出 |
| G2 | 100 | 50 | 20 条/s | 成员查询 + 100 次状态查 |
| G3 | 500 | 10 | 5 条/s | **网关 worker pool 队列深度、push 消费延迟** |

判定同上，额外要求：`push` 容器 CPU < 80%，且 `im-push` 日志中**没有** "push task channel is full" 的批量出现（出现即说明 worker pool 已满并降级为同步 goroutine）。

### 6.5 离线拉取阶梯（S6）

| 级别 | 拉取 QPS | 每次条数 | 缓存状态 |
|---|---|---|---|
| P1 | 50 | 100 | 热 |
| P2 | 200 | 100 | 热 |
| P3 | 200 | 100 | **冷**（压测前 `FLUSHDB` 只清 `goim:mongo:msg:*`，或等 TTL 过期） |
| P4 | 500 | 100 | 冷 |

通过条件：P99 ≤ 800ms，Mongo `docsExamined/keysExamined` 比值 ≈ 1（说明走的是 `doc_id` 主键区间而非集合扫描）。

### 6.6 拐点的确定方法

1. **二分逼近**：通过级 → 失败级之间反复对半，直到相邻两级 TPS 差 < 10%。
2. **看曲线形状而不是绝对值**：
   - 线性区：TPS 翻倍，P99 变化 < 1.5 倍 → 未饱和；
   - 拐点区：TPS +25%，P99 涨 > 2 倍 → 已进入饱和；
   - 崩塌区：TPS 不增反降、错误率跳变 → 超出容量，立即降档。
3. **排队验证**：在拐点处确认"瓶颈侧的队列指标在涨"（Kafka lag / `kafka_consumer_message_queue_size` / RPC P99 / Mongo 慢查询 / 网关 send 超时）。若队列指标没涨而延迟涨，说明瓶颈在**客户端**或**网络**（§9.4）。
4. **反证**：把疑似的瓶颈组件单独扩容/放宽（例如临时把 `msg-rpc` 的 `cpus` 从 0.25 提到 1.0），若拐点右移，则瓶颈确认；改完必须恢复原配置。

### 6.7 立即停止条件（任一触发）

- 任一容器 `OOMKilled` 或重启；
- 宿主可用内存 < 400MB（swap 开始抖动）；
- 磁盘使用 > 85%（Mongo/Kafka 写入失败会污染后续所有结论）；
- 错误率 > 10% 持续 60s；
- Kafka lag 在稳压期持续增长且 > 50k；
- 被测机 SSH 无法响应（说明已被打满，需立即停压并抓现场）。

---

## 7. 观测面

### 7.1 Prometheus 指标（已在代码中定义，名字可直接用）

| 指标 | 类型 | 来源 | 用途 |
|---|---|---|---|
| `websocket_active_connections` | Gauge | [websocket.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/metrics/websocket.go#L8-L14) | M1，同时用于核对客户端计数是否一致 |
| `websocket_connections_total` / `websocket_disconnections_total{reason}` | Counter | 同上 | 建连速率、断连原因分布 |
| `websocket_messages_received_total{type}` / `websocket_messages_sent_total{type}` | Counter | 同上 | 入向/出向帧速率，比值即扇出倍数 |
| `websocket_message_errors_total{reason}` | Counter | 同上 | 解压/反序列化/发送失败 |
| `websocket_auth_failed_total{reason}` | Counter | 同上 | 鉴权失败（token/userID/platform 不匹配） |
| `websocket_business_ops_total{op}` / `websocket_business_errors_total{op}` | Counter | 同上 | 按指令码拆分的成功率 |
| `websocket_business_op_duration_ms` | Histogram | 同上 | **网关内**业务耗时（不含推送），定位 msg-rpc 慢还是网关慢 |
| `websocket_message_handle_duration_ms` | Histogram | 同上 | 单帧处理耗时（含解压/编解码） |
| `kafka_producer_messages_total` / `kafka_producer_errors_total` / `kafka_producer_send_duration_seconds` | Counter/Histogram | [kafka.go](file:///c:/Users/Administrator/Desktop/goim-all/goim/pkg/metrics/kafka.go#L8-L42) | 投递成功率与耗时 |
| `kafka_consumer_messages_total` / `kafka_consumer_errors_total` / `kafka_consumer_message_queue_size` / `kafka_consumer_process_duration_seconds` | Counter/Gauge/Histogram | 同上 | **`message_queue_size` 持续 >0 即消费跟不上** |
| `localcache_invalidate_publish_total` / `_receive_total` | Counter | localcache.go | 多实例缓存失效广播（单机可忽略） |
| `cachex_version_mismatch_total` | Counter | cachex.go | 缓存版本不一致（脏读信号） |
| `go_goroutines`、`go_gc_duration_seconds`、`process_resident_memory_bytes`、`process_cpu_seconds_total` | Go 运行时 | go-zero 默认 collector | M11：goroutine 阶梯后不回落 = 泄漏 |
| zrpc 拦截器指标（`rpc_` 前缀，实际名字以 `curl /metrics` 为准） | — | go-zero zrpc Prometheus 中间件 | RPC 侧成功率/耗时 |

> **先抓一份样本再建看板**：`curl -s http://<host>:11030/metrics | grep -E '^(websocket|kafka|go_)' | head -50`，以实际输出为准配置 Prometheus 与 Grafana。

### 7.2 容器与宿主资源

```bash
# 每秒采样，落 CSV，便于事后对齐阶梯时间轴
docker stats --no-stream --format \
  '{{.Name}},{{.CPUPerc}},{{.MemUsage}},{{.MemPerc}},{{.NetIO}},{{.BlockIO}},{{.PIDs}}' \
  | sort
# 循环 1s 记录（压测窗口内常驻）
while true; do date +%s; docker stats --no-stream --format '{{.Name}},{{.CPUPerc}},{{.MemUsage}}'; sleep 1; done >> stats.csv
```

宿主：`node_exporter`（CPU/内存/磁盘 IO/网络）+ `iostat -x 1`（Mongo/Kafka 同盘 IO 争抢）+ `ss -s`（fd、TIME_WAIT）+ `/proc/net/netfilter/nf_conntrack_count`。

### 7.3 Kafka lag

```bash
bash scripts/ops.sh exec kafka /opt/kafka/bin/kafka-consumer-groups.sh \
  --bootstrap-server localhost:9092 --all-groups --describe
# 关注：msg-push-group / msg-persist-group / msg-offline-push-group 的 LAG 与 CONSUMER-ID 数量
# 单分区 topic：CONSUMER-ID 恒为 1，lag 只能靠提高处理速度消化
```

### 7.4 MongoDB 慢查询

```bash
bash scripts/ops.sh exec mongo sh -c 'mongosh -u"$MONGO_INITDB_ROOT_USERNAME" -p"$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin goim --eval "
  db.setProfilingLevel(1,{slowms:100});
  db.system.profile.find({millis:{\$gt:100}}).sort({ts:-1}).limit(5).forEach(d=>printjson({
    op:d.op, ns:d.ns, millis:d.millis, docs:d.docsExamined, keys:d.keysExamined, plan:d.planSummary
  }));
"'
```

重点看 `docsExamined` 与 `planSummary`：消息插入若出现 `COLLSCAN` 或整桶文档数十 KB 的 `UPDATE`，就是 §1.8 说的写放大。压测结束记得 `db.setProfilingLevel(0)`。

### 7.5 Redis 内存与连接数

```bash
bash scripts/ops.sh exec redis sh -c 'redis-cli --no-auth-warning -a "$REDIS_PASSWORD" info memory | egrep "used_memory_human|used_memory_peak_human|maxmemory_human|maxmemory_policy|mem_fragmentation_ratio"'
bash scripts/ops.sh exec redis sh -c 'redis-cli --no-auth-warning -a "$REDIS_PASSWORD" info clients'
bash scripts/ops.sh exec redis sh -c 'redis-cli --no-auth-warning -a "$REDIS_PASSWORD" info stats | egrep "evicted_keys|keyspace_hits|keyspace_misses|rejected_connections"'
bash scripts/ops.sh exec redis sh -c 'redis-cli --no-auth-warning -a "$REDIS_PASSWORD" --scan --pattern "goim:mongo:user:online:set" | head'
# 在线人数（与网关连接数对照）：SCARD goim:mongo:user:online:set
```

### 7.6 网关 GC 与 goroutine

```bash
curl -s http://<host>:11030/metrics | grep -E '^go_goroutines|^go_gc_duration_seconds|^process_resident_memory_bytes'
# goroutine 理论值 ≈ 连接数 × 2（readPump/writePump）+ 常量；偏离过大说明泄漏或 close 未生效
docker exec msggateway sh -c 'ls /proc/1/fd | wc -l'   # 应 ≈ 连接数 + 常量
```

### 7.7 指标异常 → 瓶颈类型对照表

| 观测现象 | 对应瓶颈 | 处置方向 |
|---|---|---|
| `websocket_active_connections` 上不去，`websocket_disconnections_total` 突增，日志有 `ConnOverMaxNumLimit` | 网关连接上限/登录策略 | 确认是否撞 `MaxConns 20000` 或"同平台 3 条"限制 |
| 连接数正常但 `disconnections` 在 60s 后成批出现 | **读超时**：客户端没回 Pong | 检查压测客户端读循环（§1.2） |
| 网关内存逼近 512MB，宿主无 OOM 但连接被拒 | 网关 `mem_limit` 到顶 | 拆分 gateway 或提高限额（需先加内存） |
| `business_op_duration_ms` P99 高 + `msg-rpc` CPU 打满 | msg-rpc 0.25 核配额 | 提高 `cpus` 或拆 RPC |
| ack 延迟高但网关指标正常、`msg-rpc` CPU 未满、Mongo 慢查询频发 | **Mongo 写放大** | 拆 Mongo / 加 cache / 降低保留期 |
| Kafka `message_queue_size` 持续 > 0、lag 单增、`push` CPU 打满 | **im-push 单分区串行** | 加分区 + 加消费者（需改 topic 与配置） |
| Redis `evicted_keys` 增长、发消息长尾抖动、推送偶发"离线" | Redis 192MB 被 LRU 逐出 | 扩 Redis 内存 / 拆数据层 |
| `go_goroutines` 阶梯下降后不回落 | 连接泄漏 | 核对 `Disconnect` 是否被调用（`Close()` 里的 `flushSendQueue` 阻塞是已知风险点） |
| 客户端侧 CPU 先满、`softnet_stat` 有丢包 | **压测机瓶颈**（假瓶颈） | 见 §9.4 |
| RPC 错误集中出现 `service overloaded` / 熔断错误 | go-zero 熔断/降载（§9.3） | 区分"业务过载"与"被框架放大"，压测环境可临时关 |

---

## 8. 结合单机资源限额的现实结论

### 8.1 连接能力推导

- 每连接内存：读/写缓冲各 1KB + `sendCh` 256 × 24B ≈ 7KB + 2 个 goroutine（初始栈 2KB，实际涨到 4–8KB）→ **30–80KB/连接**（与 `采购与部署建议.md` §2.2 一致）；
- 网关 `mem_limit 512m`，扣掉二进制常驻约 30–50MB，可用约 450MB → **理论上限 ≈ 5.6k–15k 连接**（取决于堆碎片与 GC 目标）；
- 实际还要叠加：连接建立瞬间的临时对象（握手/鉴权/在线状态）、状态心跳批量 RPC、handler 的 `sync.Pool`。

**结论**：3k–5k 稳态可预期；**5k 起必须盯内存斜率**；7k 大概率撞 80% 水位；8k 以上不建议（即使侥幸不掉线，也没有余量应对重连风暴）。

### 8.2 消息吞吐推导

单条单聊消息的服务端成本（§1.4）：5 RPC + 3 Mongo 写 + 2 Redis + Kafka 投递/消费 + 网关推送。

| 环节 | 单机能力（估算） | 是否先撞 |
|---|---|---|
| msg-rpc（0.25 核） | 单核约 2000–4000 次/s 简单 RPC，0.25 核 ≈ 500–1000/s，但含 Mongo 等待 | 中 |
| Mongo（0.5G cache，单实例） | 峰值约 800–1500 次/s 轻量写；桶文档整数组重写时显著下降 | **高（最先）** |
| Kafka（1 分区 1 副本） | 单分区顺序写通常 >5k msg/s，不是瓶颈 | 低 |
| im-push（1 消费者 4 处理器，KeySharding） | 受单分区串行 + 每消息多次 RPC 拖累，约 300–600 msg/s | **高** |
| 网关推送 | 每用户每连接一次写；3000 连接下无压力 | 低 |

**结论**：单聊 200–400 TPS 是现实区间；400 TPS 时 Mongo 的写放大与 push 的单分区串行会同时吃紧。群聊按扇出折算，100 人群 ≈ 单聊容量的 1/10–1/20。

### 8.3 "已经到瓶颈"的现象清单

按出现顺序（这是压测要验证的核心假设）：

1. `msg-rpc` 容器 CPU 长期 > 80%，ack P95 从 150ms 抬到 400ms+；
2. Mongo 慢查询（>100ms）从 0 变成持续出现，`docsExamined` 大，WiredTiger cache 命中率跌破 95%；
3. Kafka `msg-push-group` lag 开始单增，`im-push` 的 `kafka_consumer_message_queue_size` 长期 > 0；
4. ack 仍成功但**端到端延迟**先崩（P99 > 3s）——这是"落库能扛、扇出扛不住"的典型组合；
5. Redis `evicted_keys` 增长，出现"用户明明在线却被判离线"（推送丢失）；
6. 宿主 CPU > 85% 后开始出现 `service overloaded`（go-zero server 端自适应降载，`CpuThreshold` 默认 900），错误率非线性跳升；
7. 网关内存斜率变陡，最后 `OOMKilled`。

### 8.4 拆分触发点（压测结论 → 架构动作）

| 触发条件（实测） | 动作 | 参考 |
|---|---|---|
| 连接 > 5k 或网关内存 > 80% | **msggateway 独立一台 4C8G**，前置 nginx 做 WS 负载 | `采购与部署建议.md` §4.4 第 2 步 |
| Mongo 慢查询持续或 CPU > 70% | 数据层独立（Mongo/Kafka/Redis 搬到第二台） | §4.4 第 1 步 |
| Kafka lag 单增且加消费者无效 | 先加分区（1 → 3/6），再扩 `im-push` 实例 | 需改 topic 与 `Processors/Consumers` |
| 单聊 TPS 需求 > 400 | 数据层独立 + msg-rpc 提配额（0.25 → 0.5/1.0）+ push 多实例 | — |
| 需要不停机发布 | 应用至少 2 台 + CLB | §4.3 |

---

## 9. 风险与注意事项

### 9.1 对生产数据的影响与隔离

| 风险 | 后果 | 对策 |
|---|---|---|
| 压测写入真实库 | `im_messages` 膨胀、`im_user_status` 被测试用户污染、Mongo/Kafka 磁盘涨满 | **独立 compose project + 独立 database（`goim_lt`）+ 独立 `DATA_DIR`**，或整机快照后压测、压完回滚 |
| 压测用户与真实用户 ID 冲突 | 在线状态错乱、误推送 | 统一前缀 `lt_`，且压测库隔离后冲突不可能 |
| Kafka 保留 72h + Mongo 保留 7 天 | 400 TPS × 1h ≈ 144 万条，磁盘吃紧 | 压测前把 `KAFKA_LOG_RETENTION_HOURS` 降到 6、`im-cron` 的消息保留期降到 1 天（**只压测环境**） |
| RustFS 文件堆积 | 磁盘 | 上传场景限制样本量（10 个文件循环 PUT，或压完删 bucket 前缀） |
| 备份/快照与压测同盘 IO | 结论污染 | 压测窗口内停掉备份定时任务 |

### 9.2 隔离要求（最小集）

1. 独立 VM（推荐）或至少独立 compose project + 独立网络 + 独立数据目录；
2. 压测机与被压机同内网网段，**不同源 IP**；
3. 压测端口只对压测机 IP 开放（安全组 + `LOADGEN_BIND` 绑内网 IP），**绝不绑 0.0.0.0**；
4. 压测窗口内不做镜像构建、不跑备份、不升级（4C8G 上 `docker build` 会吃掉 1–2 核）；
5. 明确记录本次压测的镜像 tag 与配置快照（`docker compose config > compose.snapshot.yml`、`git rev-parse HEAD`）。

### 9.3 限流与熔断会不会干扰结果（**会，且必须提前知情**）

| 机制 | 现状（已核对） | 对压测的影响 | 处理 |
|---|---|---|---|
| nginx 限流 | 模板中**没有** `limit_req`/`limit_conn`（[default.conf.template](file:///c:/Users/Administrator/Desktop/goim-all/goim-deploy/nginx/templates/default.conf.template)） | 无 | 无需处理；但 nginx 只有 `cpus 0.5`、`mem_limit 96m`，8k WS 时它会成为新的瓶颈点——端到端场景要单独看 nginx |
| 网关连接上限 | `MaxConns: 20000` | 超过即拒绝，错误码 `ConnOverMaxNumLimit` | 上限内压测；超过时属"配置闸门"而非"容量结论" |
| 多端登录策略 | `allow_multi`：单用户 10 连接、**同平台 3 连接** | 一用户多连接会被踢，表现为"莫名 2002" | 一用户一连接；若刻意测多端，明确标注 |
| go-zero zrpc **客户端熔断** | `Middlewares.Breaker` 默认 `true`（zrpc internal/config.go） | 下游错误率升高会触发熔断，错误被**放大**且延迟"看起来"变好（快速失败） | 压测环境在对应 `RpcClientConf` 下加 `Middlewares: {Breaker: false}`；或至少在报告里单独统计熔断错误 |
| go-zero zrpc **服务端降载** | `RpcServerConf.CpuThreshold` 默认 `900`，zrpc server 会挂 `load.NewAdaptiveShedder`（CPU 负载超阈值时拒新请求，返回 `service overloaded`） | CPU 打满后错误率阶跃，掩盖真实排队延迟 | 记录首次出现时间点，作为"CPU 饱和"的明确证据；不要当成随机故障 |
| RPC 客户端超时 | `Timeout` 默认 `2000ms`（`NonBlock` 默认 true） | 饱和时表现为 2s 超时而非长尾，P99 会被"截断" | 报告中同时给"超时占比"，不要只看分位 |
| push worker pool | 队列 1024，满则**降级为同步 goroutine** | 群聊高峰会出现大量 goroutine，内存与延迟同时恶化 | 观察网关 `go_goroutines` 与日志 "push task channel is full" |
| 登录策略 token 上限 | 同用户 10 token | 反复签发同用户 token 会让旧 token 失效 | 一用户只签一次 |

### 9.4 压测机自身成为瓶颈的识别方法

| 检查项 | 命令 | 判据 |
|---|---|---|
| 压测进程 CPU | `pidstat -p <pid> 1` / `top -H` | 单进程 > 70% 单核总量（4C 即 280%），或持续跑满 |
| 客户端协程排队 | 客户端埋点：`并发 workers` vs `Little's Law 需求值`（§2.2） | 需求值 > worker 数 → 客户端在限流 |
| 网络软中断丢包 | `grep -E '^ *[0-9]' /proc/net/softnet_stat`（第 2 列是 drop） | drop 持续增长 |
| 端口/conntrack | `ss -s`、`/proc/sys/net/netfilter/nf_conntrack_count` | TIME_WAIT 占满 `ip_local_port_range`，或 conntrack > 80% |
| fd 上限 | `ulimit -n`、`ls /proc/<pid>/fd | wc -l` | 接近上限 |
| 时钟与采样 | 客户端统计线程是否滞后（打点队列长度） | 打点队列持续增长 → 统计成为瓶颈 |

**交叉验证法（最可靠）**：同一档位**加一台压测机分摊 50% 负载**。若服务端指标不变而客户端 CPU 减半、延迟下降 → 之前测到的是压测机上界；若延迟不变 → 瓶颈确实在服务端。这个方法在出报告前对"拐点级"必须做一次。

### 9.5 其他注意事项

- **别在压测中改配置**：任何 `mem_limit`/`cpus`/`PingPeriod` 改动都会让当级数据不可比；要改就改完重跑该级。
- **`PingPeriod: 5` 是配置幻觉**（§1.2）。如果报告里写"5s 心跳"，是错的；实际 54s。
- **`sdkType=go` 会静默回退 JSON**（§1.1），不影响功能但会让"用 gob 省 CPU"的实验结论完全错误。
- **压测结束必须复位**：`setProfilingLevel(0)`、恢复 `KAFKA_LOG_RETENTION_HOURS`、删掉 `docker-compose.loadtest.yml` 的端口映射、停掉采样脚本。
- **Kafka 单副本**：压测期间重启 Kafka 会丢未消费消息，属于"压测环境可接受、结论中须注明"的偏差。

---

## 10. 执行清单（Runbook）

> 前置：本文获批、压测机就绪、被测环境为**独立压测库**或有整机快照。

### 步骤 1：环境与快照（10min）

```bash
cd /opt/goim-all/goim-deploy
git -C .. rev-parse HEAD > /tmp/lt-baseline.txt
docker compose config > /tmp/compose.snapshot.yml
docker compose ps > /tmp/ps.snapshot.txt
sudo bash scripts/host-tuning.sh
sudo sysctl -w net.netfilter.nf_conntrack_max=262144
free -h; nproc; df -h /
```

### 步骤 2：开启压测端口与指标（5min）

```bash
# 1) 写 docker-compose.loadtest.yml（§5.3），安全组只放压测机 IP
# 2) 起临时 Prometheus（只挂 docker 网络，不发布端口）
docker compose -f docker-compose.yml -f docker-compose.loadtest.yml up -d prometheus
# 3) 校验可达性
curl -s -o /dev/null -w '%{http_code}\n' http://<VM_IP>:11030/metrics
nc -zv <VM_IP> 50001 && nc -zv <VM_IP> 18040
```

### 步骤 3：造数（30–60min，可提前做）

```bash
# 3.1 token
./lt/bin/gentoken -admin-secret "$ADMIN_SECRET" -base https://<域名> -users 10000 -out /data/lt/tokens.txt
# 3.2 群（10/100/500 三档）
./lt/bin/seedgroup -tokens /data/lt/tokens.txt -plan /data/lt/groups.json
# 3.3 历史消息（每会话 1000 条，走 msg.rpc AddMsgs）
./lt/bin/seedmsg -addr <VM_IP>:18040 -plan /data/lt/groups.json -per-conv 1000
# 3.4 校验
mongosh ... --eval 'db.im_messages.countDocuments({}); db.im_groups.countDocuments({})'
```

### 步骤 4：基线（10min 空载）

记录：`docker stats`、全部 `/metrics`、Redis `info`、Mongo `serverStatus`、`ss -s`、`nf_conntrack_count`。

### 步骤 5：按 §6 逐档执行

```bash
# 连接档
./lt/bin/wsload -mode conn -addr <VM_IP>:50001 -tokens /data/lt/tokens.txt \
  -conns 5000 -ramp 300 -hold 15m -report /data/lt/r-conn-5000.json

# 单聊档（复用已建立连接）
./lt/bin/wsload -mode chat -addr <VM_IP>:50001 -tokens /data/lt/tokens.txt \
  -conns 3000 -rate 400 -hold 6m -sample 100% -report /data/lt/r-chat-400.json

# 群聊档
./lt/bin/wsload -mode group -addr <VM_IP>:50001 -tokens /data/lt/tokens.txt \
  -group-plan /data/lt/groups.json -size 100 -rate 20 -hold 6m -report /data/lt/r-group-100.json

# 拉取档
./lt/bin/wsload -mode pull -addr <VM_IP>:50001 -tokens /data/lt/tokens.txt \
  -qps 200 -per-req 100 -cold -hold 5m -report /data/lt/r-pull-200.json

# 上传档（k6）
k6 run -e FILES_ORIGIN=https://files.<域名> -e TOKENS=/data/lt/tokens.txt ./lt/k6/upload.js

# 鉴权档（k6）
k6 run -e BASE=https://<域名> -e ADMIN_SECRET=$ADMIN_SECRET ./lt/k6/auth.js  # 只打 parse_token 以免改写 token store
```

每档结束立刻快照：

```bash
TS=$(date +%Y%m%d-%H%M%S); mkdir -p /data/lt/snap/$TS
docker stats --no-stream > /data/lt/snap/$TS/stats.txt
for p in 11010 11030 11040 11050 28040 28060; do
  curl -s http://<VM_IP>:$p/metrics > /data/lt/snap/$TS/metrics-$p.txt
done
bash scripts/ops.sh exec kafka /opt/kafka/bin/kafka-consumer-groups.sh \
  --bootstrap-server localhost:9092 --all-groups --describe > /data/lt/snap/$TS/kafka-lag.txt
```

### 步骤 6：收尾

```bash
docker compose -f docker-compose.yml -f docker-compose.loadtest.yml stop prometheus
docker compose up -d --force-recreate msggateway im-api msg-rpc user-rpc auth-rpc   # 收回端口
bash scripts/ops.sh exec mongo ... --eval 'db.setProfilingLevel(0)'
bash scripts/ops.sh health
```

### 步骤 7：报告必填表

| 档位 | 目标 | 实测 TPS/连接 | ack P99 | e2e P99 | 错误率 | 触达率 | 首要瓶颈 | 结论 |
|---|---|---|---|---|---|---|---|---|
| C-3000 | 3000 连接 | | — | — | | — | | 通过/失败 |
| C-5000 | 5000 连接 | | — | — | | — | | |
| M-200 | 200 TPS | | | | | | | |
| M-400 | 400 TPS | | | | | | | |
| G-100 | 100 人群 | | | | | | | |
| P-200 | 200 QPS | | | | | | | |

---

## 附录 A. 脚本骨架（不完整实现）

### A.1 WS 压测客户端（Go）

```go
// lt/cmd/wsload/main.go
package main

// 复用：github.com/PaperMan11/goim/pkg/protocol/sdkws（protobuf 业务体）
// 复用：github.com/gorilla/websocket（与服务端同库）
// 协议常量（1003/2001/2003）与 Request/Response 信封需本地复制，见
// goim/im-msggateway/internal/{protocol.go,types.go}（internal 包不可导入）

type Request struct {
	ReqIdentifier int    `json:"reqIdentifier"`
	Token         string `json:"token"`
	SenderID      string `json:"senderID"`
	OperationID   string `json:"operationID"`
	MsgIncr       string `json:"msgIncr"`
	Data          []byte `json:"data"` // sdkws.* 的 proto.Marshal 结果，JSON 下自动 base64
}

const (
	reqSendMsg  = 1003
	pushMsg     = 2001
	reqPullBySeq = 1002
)

type client struct {
	userID string
	conn   *websocket.Conn
	sendCh chan []byte
	// 账本：用于 M7/M8/M9
	sent map[string]struct{} // key: convID|seq（来自 ack）
	recv map[string]struct{} // key: convID|seq（来自 2001）
}

func (c *client) dial(addr, token string) error {
	u := url.URL{Scheme: "ws", Host: addr, Path: "/ws"}
	q := u.Query()
	q.Set("userID", c.userID)
	q.Set("token", token)
	q.Set("platformID", "5")
	q.Set("deviceID", "lt-"+c.userID)
	q.Set("sendResponse", "true")
	q.Set("compression", "none")
	q.Set("sdkType", "normal") // 不要用 "go"：服务端未注册，会回退 JSON
	u.RawQuery = q.Encode()
	conn, _, err := websocket.DefaultDialer.Dial(u.String(), nil)
	if err != nil {
		return err
	}
	c.conn = conn
	// 必须常驻读循环：gorilla 只在 ReadMessage 期间自动回 Pong，
	// 否则服务端 60s 读超时（见 ws_connection.go pongWait）会踢连接
	go c.readLoop()
	return nil
}

func (c *client) readLoop() {
	for {
		_, raw, err := c.conn.ReadMessage()
		if err != nil {
			return
		}
		var resp struct {
			ReqIdentifier int    `json:"reqIdentifier"`
			MsgIncr       string `json:"msgIncr"`
			ErrCode       int    `json:"errCode"`
			Data          []byte `json:"data"`
		}
		if err := json.Unmarshal(raw, &resp); err != nil {
			continue
		}
		switch resp.ReqIdentifier {
		case reqSendMsg:
			var ack sdkws.UserSendMsgResp
			_ = proto.Unmarshal(resp.Data, &ack)
			recordAckLatency(resp.MsgIncr)             // M5
			c.sent[ack.ConversationID+"|"+itoa(ack.Seq)] = struct{}{}
		case pushMsg:
			var push sdkws.PushMessages
			_ = proto.Unmarshal(resp.Data, &push)
			for conv, msgs := range push.Msgs {
				for _, m := range msgs.Msgs {
					c.recv[conv+"|"+itoa(m.Seq)] = struct{}{} // M7
					recordE2ELatency(m.ClientMsgID)           // M6
				}
			}
		}
	}
}

// sendMsg 只负责组包投递；ack 配对与延迟统计在 readLoop 里做
func (c *client) sendMsg(recvID string, opt sendOpt) error {
	md := &sdkws.MsgData{
		SendID: c.userID, RecvID: recvID,
		ClientMsgID: newClientMsgID(), SenderPlatformID: 5,
		SessionType: int32(opt.SessionType), GroupID: opt.GroupID,
		MsgFrom: 100, ContentType: 101,
		Content: `{"text":"load","atUsers":[]}`,
		Options: map[string]bool{
			"history": true, "persistent": true, "offlinePush": true,
			"unreadCount": false, "conversationUpdate": true, "senderSync": true,
		},
	}
	body, _ := proto.Marshal(md)
	msgIncr := nextIncr()
	recordSendTime(msgIncr)
	return c.conn.WriteJSON(Request{
		ReqIdentifier: reqSendMsg, Token: c.token, SenderID: c.userID,
		OperationID: "lt-" + msgIncr, MsgIncr: msgIncr, Data: body,
	})
}

func main() {
	// flag: -mode conn|chat|group|pull  -conns -ramp -rate -hold -report
	// conn 模式：只 dial + 保持（不发包，靠读循环回 Pong）
	// chat/group：按 rate 均匀打点，用 ticker + 令牌桶
	// 每 5s 输出一次中间态（连接数、TPS、P50/P95/P99、错误码分布）
	// 结束时输出 JSON：{conns, tps, ack_p50/95/99, e2e_p50/95/99,
	//                  reach_rate, final_consistency, err_breakdown}
}
```

关键约束（都是 §1 的结论，写进代码里省返工）：

- `sdkType=normal`；
- 读循环常驻（Pong 由 gorilla 自动回）；
- `msgIncr` 全局唯一用于 ack 配对；
- 每连接一个发送协程 + 一个接收协程，不要多协程共享 `websocket.Conn`（gorilla 不支持并发写）。

### A.2 k6 骨架（im-api 读接口）

```js
import http from 'k6/http';
import { check } from 'k6';
import { Trend, Rate } from 'k6/metrics';

const dur = new Trend('api_pull_duration');
const errRate = new Rate('api_errors');

export const options = {
  scenarios: {
    api_pull: {
      executor: 'ramping-arrival-rate',
      startRate: 50, timeUnit: '1s',
      preAllocatedVUs: 100, maxVUs: 400,
      stages: [
        { target: 50,  duration: '1m' },
        { target: 200, duration: '2m' },
        { target: 200, duration: '6m' },
        { target: 0,   duration: '1m' },
      ],
    },
  },
};

const tokens = open(__ENV.TOKENS).trim().split('\n'); // userID\tplatform\ttoken

export default function () {
  const [, , token] = tokens[__VU % tokens.length].split('\t');
  const res = http.post(
    `${__ENV.BASE}/api/v1/msg/pull_msg_by_seq`,
    JSON.stringify({ userID: 'lt_user_000001', conversationID: 'si_lt_user_000001_lt_user_000002',
                     begin: 1, end: 100, num: 100, order: 1 }),
    { headers: { 'Content-Type': 'application/json', token, operationID: `k6-${__VU}-${__ITER}` } },
  );
  dur.add(res.timings.duration);
  errRate.add(res.status !== 200);
  check(res, { 'status 200': (r) => r.status === 200 });
}
```

### A.3 vegeta 骨架（恒定速率长稳压测）

```bash
# 适用于"稳在 300 QPS 跑 30min 看漂移"，不适合阶梯
echo "POST https://<域名>/api/v1/msg/newest_seq
Content-Type: application/json
token: <TOKEN>
operationID: veg-1
@/data/lt/body.json" > targets.txt

vegeta attack -targets targets.txt -rate 300 -duration 30m -timeout 3s \
  | tee results.bin | vegeta report -type='hist[0,100ms,300ms,1s,3s]'
vegeta plot results.bin > plot.html
```

### A.4 观测采集脚本骨架

```bash
#!/usr/bin/env bash
# lt/collect.sh —— 压测窗口常驻，1s 一条，落 CSV 便于和阶梯时间轴对齐
set -uo pipefail
OUT=${1:-/data/lt/collect.csv}
echo "ts,container,cpu_pct,mem_used,mem_pct,pids" > "$OUT"
while true; do
  ts=$(date +%s)
  docker stats --no-stream --format "{{.Name}},{{.CPUPerc}},{{.MemUsage}},{{.MemPerc}},{{.PIDs}}" \
    | sed "s/^/$ts,/" >> "$OUT"
  echo "$ts,$(cat /proc/net/netfilter/nf_conntrack_count 2>/dev/null),$(ss -s | tr '\n' '|')" >> "${OUT%.csv}-host.csv"
  sleep 1
done
```

### A.5 ghz 脚本骨架（按 RPC 拆分）

```bash
# 只测落库段的 msg.rpc（无 WS、无推送），与 WS 场景做差集
for qps in 100 200 400 800; do
  ghz --insecure --proto ./pkg/protocol/msg/msg.proto -i ./pkg/protocol \
      --call openim.msg.msg/SendMsg -d @sendmsg.json \
      --metadata '{"operationID":"lt-ghz","opUserID":"lt_user_000001","platform":"Web"}' \
      -c $((qps/10)) -q $qps -z 4m --format json \
      127.0.0.1:18040 > "/data/lt/ghz-msg-$qps.json"
done
```

> `sendmsg.json` 里的 `clientMsgID` 必须每请求不同，否则会命中幂等唯一索引走进"读回"分支，把写路径压力测成读路径。ghz 支持模板变量，参考 §4.4 的 `{{.RequestNumber}}`。

---

## 附录 B. 常见异常速查

| 现象 | 最可能原因 | 验证 | 处置 |
|---|---|---|---|
| 连接 60s 后成批掉线 | 客户端没读循环，没回 Pong | 看 `websocket_disconnections_total` 的 reason 与时间点 | 修客户端（§1.2） |
| 连接建立直接 HTTP 4xx | 握手参数与 token 不一致（userID/platformID） | `websocket_auth_failed_total{reason}` | 对齐 token 内容 |
| 一用户多连接莫名收到 2002 | `allow_multi` 同平台上限 3 | 网关日志 | 一用户一连接 |
| 发消息返回 1002 | ghz/客户端 `opUserID` ≠ `sendID` | 日志 `access denied` | 对齐 metadata |
| 发消息返回 90002 | Mongo 写失败（连接数/磁盘/锁） | Mongo 日志、`db.serverStatus().connections` | 降档；查磁盘与水线 |
| 发消息返回 90004 | Kafka 投递失败 | `kafka_producer_errors_total` | 查 Kafka 健康与磁盘 |
| 推送收不到但 ack 成功 | im-push 消费滞后 / 用户被判离线 | Kafka lag、Redis ZSET | 见 §7.7 |
| 群消息只有部分人收到 | 成员列表变更 / 网关 worker 队列满 | `im-push` 日志、`go_goroutines` | 见 §7.7 |
| 拉取结果缺条 | 消息未落库即被拉（读扩散时序） | 对比 ack seq 与拉取 seq | 属预期窗口，需在客户端补洞后重试 |
| 延迟突然变好但错误率飙升 | 客户端熔断（Breaker）或服务端降载 | 错误文本 `service overloaded` / 熔断错误 | 见 §9.3 |
