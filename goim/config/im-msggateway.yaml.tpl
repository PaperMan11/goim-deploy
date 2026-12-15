Name: im-msggateway
Mode: pro
ListenOn: 0.0.0.0:60001
Etcd:
  Hosts:
    - ${ETCD_ADDR}
  Key: msggateway.rpc
Prometheus:
  Host: 0.0.0.0
  Port: 11030
  Path: /metrics
# 链路追踪：WS 网关连接数最多，采样率单独给（默认 0.05），避免压测时打爆 jaeger
Telemetry:
  Name: im-msggateway
  Endpoint: ${OTEL_ENDPOINT}
  Batcher: otlpgrpc
  Sampler: ${OTEL_SAMPLER_GATEWAY}
Log:
  Stat: false
  Mode: console
  Encoding: plain
  Level: info

WsServer:
  Host: 0.0.0.0
  Port: 50001
  # 单机 4C8G 建议：连接数与单条消息大小都收敛，避免慢客户端把内存打满
  MaxConns: 20000
  MaxMsgSize: 262144
  WriteWait: 10
  PongWait: 60
  PingPeriod: 5
  # 消息级 span 采样比例：0=关闭（默认）。连接级事件（握手/鉴权/上线/断连/心跳超时）
  # 始终按 Telemetry.Sampler 采样；消息级只在排障时临时调高（如 1.0）。
  MsgTraceSample: ${WS_MSG_TRACE_SAMPLE}
  EnableAuth: true
  LoginStrategy:
    LoginStrategy: allow_multi
    MaxConnPerUser: 10
    MaxConnPerUserPerPlatform: 3

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: msggateway-cache
  Topic: msggateway-topic

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"
  Key: im-msggateway.redis

Mongo:
  Uri: "${MONGO_URI}"
  Database: goim

AuthRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: auth.rpc
  Stub: false
  EnableCache: false

UserRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: user.rpc
  Stub: false
  EnableCache: false

MsgRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: msg.rpc
  Stub: false
  EnableCache: false

PushRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: push.rpc
  Stub: false
  EnableCache: false
