Name: user.rpc
ListenOn: 0.0.0.0:18060
Mode: pro
Etcd:
  Hosts:
    - ${ETCD_ADDR}
  Key: user.rpc

Log:
  ServiceName: user.rpc
  Stat: false
  Mode: console
  Encoding: plain
  Level: info

Prometheus:
  Host: 0.0.0.0
  Port: 28060
  Path: /metrics
# 链路追踪：Name 与顶层 Name 一致（全局唯一）；采样统一由 OTEL_SAMPLER_RPC 注入
Telemetry:
  Name: user.rpc
  Endpoint: ${OTEL_ENDPOINT}
  Batcher: otlpgrpc
  Sampler: ${OTEL_SAMPLER_RPC}

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"
  Key: user.redis

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: user-cache
  Topic: user-cache-topic

Mongo:
  Uri: "${MONGO_URI}"
  Database: goim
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
