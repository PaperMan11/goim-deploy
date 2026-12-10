Name: im-api
Host: 0.0.0.0
Port: 18880
Mode: pro
Log:
  ServiceName: im-api
  Stat: false
  Mode: console
  Encoding: plain
  Level: info
Prometheus:
  Host: 0.0.0.0
  Port: 11010
  Path: /metrics

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: api-cache
  Topic: api-topic

Mongo:
  Uri: "${MONGO_URI}"
  Database: goim
  EnableCache: false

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

RelationRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: relation.rpc
  Stub: false
  EnableCache: false

MsgRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: msg.rpc
  Stub: false
  EnableCache: false

GroupRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: group.rpc
  Stub: false
  EnableCache: false

ConvRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: conversation.rpc
  Stub: false
  EnableCache: false

ThirdRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: third.rpc
  Stub: false
  EnableCache: false
