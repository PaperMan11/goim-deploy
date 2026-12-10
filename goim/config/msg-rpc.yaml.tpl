Name: msg.rpc
ListenOn: 0.0.0.0:18040
Mode: pro
Etcd:
  Hosts:
    - ${ETCD_ADDR}
  Key: msg.rpc

Log:
  ServiceName: msg.rpc
  Stat: false
  Mode: console
  Encoding: plain
  Level: info

Prometheus:
  Host: 0.0.0.0
  Port: 28040
  Path: /metrics

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"
  Key: msg.redis

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: msg-cache
  Topic: msg-cache-topic

Mongo:
  Uri: "${MONGO_URI}"
  Database: goim
  EnableCache: false

MsgTransferProducer:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-transfer-topic
  GroupID: msg-transfer-group

# 用户消息同步落库成功后投递（携带 seq），im-push 消费下发
MsgPushProducer:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-push-topic
  GroupID: msg-push-group

SendMsgNeedRelationVerify: false

UserRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: user.rpc
  Stub: false
  EnableCache: false

ConvRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: conversation.rpc
  Stub: false
  EnableCache: false

RelationRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: relation.rpc
  Stub: false
  EnableCache: false

GroupRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: group.rpc
  Stub: false
  EnableCache: false

MsgRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: msg.rpc
  Stub: false
  EnableCache: false
