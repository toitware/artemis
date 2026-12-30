// Copyright (C) 2026 Toitware ApS.

import artemis.service.brokers.broker show BrokerConnection BrokerService
import artemis.service.containers show ContainerManager
import artemis.service.device show Device
import artemis.service.run.null-pin-trigger show NullPinTriggerManager
import artemis.service.run.null-watchdog show NullWatchdog
import artemis.service.scheduler show Scheduler
import artemis.service.storage show Storage
import artemis.service.synchronize show SynchronizeJob
import expect show *
import log
import monitor
import net
import uuid show Uuid
import watchdog show Watchdog WatchdogServiceClient
import watchdog.provider as watchdog

/**
Tests that Artemis fetches the image of a container again, if the state of the
  device contains the container, but its image isn't in the flash.
*/

main:
  (watchdog.WatchdogServiceProvider --system-watchdog=NullWatchdog).install
  client := (WatchdogServiceClient).open as WatchdogServiceClient
  dog := client.create "toit.io/artemis"
  dog.start --s=10

  test-missing-image dog

  // The watchdog provider would keep the process running.
  exit 0

create-device storage/Storage -> Device:
  id := Uuid.uuid5 "missing-container-image" "test"
  return Device
      --id=id
      --hardware-id=id
      --organization-id=id
      --storage=storage
      --firmware-state={
        "firmware": "fw",
        "max-offline": 60,
        "connections": [],
      }

/** A broker with a goal that never changes. */
class TestBroker implements BrokerService BrokerConnection:
  goal_/Map? := ?
  fetched/List ::= []
  on-fetch/Lambda

  constructor .goal_ --.on-fetch:

  connect --network/net.Client --device/Device -> BrokerConnection: return this
  fetch-goal-state --wait/bool -> Map?:
    // Only return the goal once. It doesn't change after that.
    result := goal_
    goal_ = null
    return result
  fetch-image id/Uuid [block] -> none:
    fetched.add id
    on-fetch.call
    throw "NO_IMAGE"
  fetch-firmware id/string --offset/int=0 [block] -> none: unreachable
  report-state state/Map -> none:
  report-event --type/string data/any -> none:
  close -> none:

test-missing-image dog/Watchdog:
  storage := Storage
  storage.flash-store Device.FLASH-CURRENT-STATE_ null

  present := Uuid.uuid5 "missing-container-image" "present"
  missing := Uuid.uuid5 "missing-container-image" "missing"
  apps := {
    "present": { "id": "$present", "triggers": {:} },
    "missing": { "id": "$missing", "triggers": {:} },
  }
  device := create-device storage
  apps.do: | name description | device.state-container-install-or-update name description

  // The device restarts, but one image is gone.
  device = create-device storage
  scheduler := Scheduler log.default device --watchdog=dog
  manager := ContainerManager log.default scheduler NullPinTriggerManager
  manager.images_.add present
  names := manager.load device.current-state {:}
  expect-structural-equals ["missing"] names
  device.state-containers-missing names
  expect-structural-equals ["present"] device.current-state["apps"].keys

  goal := {
    "firmware": "fw",
    "max-offline": 60,
    "connections": [],
    "apps": apps,
  }
  done := monitor.Latch
  broker := TestBroker goal --on-fetch=:: done.set true
  synchronizer := SynchronizeJob
      log.default
      device
      manager
      broker
      []
      null
      --storage=storage
  scheduler.add-job synchronizer
  task --background:: scheduler.run
  with-timeout --ms=20_000: done.get
  expect-equals missing broker.fetched.first
  storage.flash-store Device.FLASH-CURRENT-STATE_ null
