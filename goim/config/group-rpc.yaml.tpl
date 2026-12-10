Name: group.rpc
ListenOn: 0.0.0.0:18030
Mode: pro
Etcd:
  Hosts:
    - ${ETCD_ADDR}
  Key: group.rpc

Log:
  ServiceName: group.rpc
  Stat: false
  Mode: console
  Encoding: plain
  Level: info

Prometheus:
  Host: 0.0.0.0
  Port: 28030
  Path: /metrics

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"
  Key: group.redis

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: group-cache
  Topic: group-cache-topic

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

ConvRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: conversation.rpc
  Stub: false
  EnableCache: false
