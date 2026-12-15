Name: auth.rpc
ListenOn: 0.0.0.0:18010
Mode: pro
Etcd:
  Hosts:
    - ${ETCD_ADDR}
  Key: auth.rpc

Log:
  ServiceName: auth.rpc
  Stat: false
  Mode: console
  Encoding: plain
  Level: info

Prometheus:
  Host: 0.0.0.0
  Port: 28010
  Path: /metrics
# 链路追踪：Name 与顶层 Name 一致（全局唯一）；采样统一由 OTEL_SAMPLER_RPC 注入
Telemetry:
  Name: auth.rpc
  Endpoint: ${OTEL_ENDPOINT}
  Batcher: otlpgrpc
  Sampler: ${OTEL_SAMPLER_RPC}

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"
  Key: auth.redis

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: auth-cache
  Topic: auth-cache-topic

UserRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: user.rpc
  Stub: false
  EnableCache: false

MsgGatewayRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: msggateway.rpc
  Stub: false
  EnableCache: false

LoginStrategy:
  LoginStrategy: allow_multi
  MaxConnPerUser: 10
  MaxConnPerUserPerPlatform: 3

# get_admin_token 接口的共享密钥，必须与 goim-business 的 IM 管理密钥一致
AdminSecret: "${ADMIN_SECRET}"

JwtAuth:
  AccessSecret: "${JWT_ACCESS_SECRET}"
  AccessExpire: 86400
  Issuer: goim
