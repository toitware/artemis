// Copyright (C) 2026 Toitware ApS.

import artemis.cli.broker show Broker
import artemis.shared.server-config show ServerConfigHttp
import cli show Cli
import expect show *
import monitor
import uuid show Uuid

import ..tools.http-servers.public.broker show HttpBroker
import .utils

MAX-ROWS ::= 1000
DEVICE-COUNT ::= 1100
EVENT-COUNT ::= 5

/**
A broker that cuts off long results without an error.

That's what Supabase does if a function returns more than 'max_rows' rows.
*/
class LimitedHttpBroker extends HttpBroker:
  constructor:
    super 0

  get-devices data/Map -> List:
    return limit_ (super data)

  get-events data/Map -> List:
    return limit_ (super data)

  limit_ rows/List -> List:
    return rows.size > MAX-ROWS ? rows[..MAX-ROWS] : rows

main:
  server := LimitedHttpBroker
  port-latch := monitor.Latch
  server-task := task:: server.start port-latch
  try:
    config := ServerConfigHttp "limited"
        --host="localhost"
        --port=port-latch.get
        --path="/"
        --use-tls=false
        --root-certificate-ders=null
        --admin-headers={"X-Artemis-Header": "true"}
        --device-headers=null
    with-tmp-config-cli: | cli/Cli |
      broker := Broker
          --server-config=config
          --fleet-id=random-uuid
          --organization-id=TEST-ORGANIZATION-UUID
          --tmp-directory="unused"
          --short-strings=null
          --cli=cli
      try:
        test server broker
      finally:
        broker.close
  finally:
    server.close
    server-task.cancel

test server/HttpBroker broker/Broker:
  device-ids := List DEVICE-COUNT: random-uuid
  device-ids.do: | id/Uuid |
    server.create-device --device-id="$id" --state={
      "identity": {
        "device_id": "$id",
        "organization_id": "$TEST-ORGANIZATION-UUID",
        "hardware_id": "$id",
      },
    }
    EVENT-COUNT.repeat:
      server.report-event {
        "_device_id": "$id",
        "_type": "get-goal",
        "_data": it,
      }

  expect-equals DEVICE-COUNT (broker.get-devices --device-ids=device-ids).size

  expect-equals DEVICE-COUNT (broker.get-last-events --device-ids=device-ids).size

  events := broker.get-goal-request-events --device-ids=device-ids --limit=EVENT-COUNT
  expect-equals DEVICE-COUNT events.size
  events.do --values: expect-equals EVENT-COUNT it.size

  expect (broker.get-devices --device-ids=[]).is-empty
  expect (broker.get-last-events --device-ids=[]).is-empty
