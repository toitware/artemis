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
import io
import log
import net
import system.containers
import uuid show Uuid
import watchdog show Watchdog WatchdogServiceClient
import watchdog.provider as watchdog

import .utils

/**
Tests that Artemis frees the flash of container images that it doesn't need.
*/

main:
  (watchdog.WatchdogServiceProvider --system-watchdog=NullWatchdog).install
  client := (WatchdogServiceClient).open as WatchdogServiceClient
  dog := client.create "toit.io/artemis"
  dog.start --s=10

  test-failed-download dog
  test-old-images dog
  test-validation-with-full-flash

  // The watchdog provider would keep the process running.
  exit 0

create-device storage/Storage --firmware/string --apps/Map -> Device:
  id := Uuid.uuid5 "container-image" "test"
  return Device
      --id=id
      --hardware-id=id
      --organization-id=id
      --storage=storage
      --firmware-state={
        "firmware": firmware,
        "max-offline": 60,
        "connections": [],
        "apps": apps,
      }

/** A reader that fails after the first bytes, as if the connection was lost. */
class FailingReader extends io.Reader:
  is-first_/bool := true

  constructor .content-size:

  content-size/int

  read_ -> ByteArray?:
    if not is-first_: throw "CONNECTION_LOST"
    is-first_ = false
    return ByteArray 128

test-failed-download dog/Watchdog:
  device := create-device Storage --firmware="fw" --apps={:}
  scheduler := Scheduler log.default device --watchdog=dog
  manager := ContainerManager log.default scheduler NullPinTriggerManager

  // Find a size for which there isn't enough space for two images.
  size := 128 * 1024 * 1024
  while true:
    writer/containers.ContainerImageWriter? := null
    catch: writer = containers.ContainerImageWriter size
    if writer:
      writer.close
      break
    size = size * 3 / 4

  3.repeat:
    expect-throw "CONNECTION_LOST":
      id := random-uuid
      manager.create
          --name="test"
          --id=id
          --description={ "id": "$id" }
          --state=null
          --reader=FailingReader size

/** A broker that always has the same goal. */
class TestBroker implements BrokerService BrokerConnection:
  goal/Map

  constructor .goal:

  connect --network/net.Client --device/Device -> BrokerConnection: return this
  fetch-goal-state --wait/bool -> Map?: return goal
  fetch-image id/Uuid [block] -> none: unreachable
  fetch-firmware id/string --offset/int=0 [block] -> none: unreachable
  report-state state/Map -> none:
  report-event --type/string data/any -> none:
  close -> none:

test-old-images dog/Watchdog:
  storage := Storage
  storage.flash-store Device.FLASH-CURRENT-STATE_ null

  // The device has the containers "kept" and "dropped" in addition to the ones of
  // its firmware.
  kept := random-uuid
  dropped := random-uuid
  device := create-device storage --firmware="old" --apps={:}
  device.state-container-install-or-update "kept" { "id": "$kept" }
  device.state-container-install-or-update "dropped" { "id": "$dropped" }

  // The device is updated to a new firmware, which is then validated.
  device = create-device storage --firmware="new" --apps={:}
  device.firmware-validated
  // It loses power before it reaches its goal.
  device = create-device storage --firmware="new" --apps={:}

  scheduler := Scheduler log.default device --watchdog=dog
  manager := ContainerManager log.default scheduler NullPinTriggerManager
  // Pretend that there are images in the flash.
  unrelated := random-uuid
  manager.images_.add-all [kept, dropped, unrelated]
  manager.load device.current-state {:}

  goal := {
    "firmware": "new",
    "max-offline": 60,
    "connections": [],
    "apps": { "kept": { "id": "$kept", "triggers": { "boot": 1 } } },
  }
  synchronizer := SynchronizeJob
      log.default
      device
      manager
      TestBroker goal
      []
      null
      --storage=storage
  scheduler.add-job synchronizer
  scheduler.run

  // The image that the goal still uses must not be downloaded again.
  expect (manager.images_.contains kept)
  expect-not (manager.images_.contains dropped)
  // Images that Artemis doesn't know could belong to a container.
  expect (manager.images_.contains unrelated)
  expect-null device.old-images
  storage.flash-store Device.FLASH-CURRENT-STATE_ null

/** A storage that has no space left for additional entries. */
class FullStorage extends Storage:
  flash-store key/string value/any -> none:
    if value != null: throw "OUT_OF_SPACE"
    super key value

test-validation-with-full-flash:
  storage := Storage
  id := random-uuid
  device := create-device storage --firmware="old" --apps={:}
  device.state-container-install-or-update "test" { "id": "$id" }

  device = create-device FullStorage --firmware="new" --apps={:}
  // An exception would make Artemis roll back the firmware.
  device.firmware-validated
  expect-null (storage.flash-load Device.FLASH-CURRENT-STATE_)
