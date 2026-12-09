# Managed by mongo-bootstrap.sh (Terraform-rendered source in /opt/mongodb).
# Bootstrap-owned: this file intentionally has NO security/keyFile block while
# the replica set is initialized and users are created. mongo-bootstrap.sh
# appends keyFile + authorization only after that, then restarts mongod.
storage:
  dbPath: /var/lib/mongodb

systemLog:
  destination: file
  logAppend: true
  path: /var/log/mongodb/mongod.log

net:
  port: 27017
  bindIp: 0.0.0.0

replication:
  replSetName: "${repl_set_name}"
