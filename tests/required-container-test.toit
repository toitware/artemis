// Copyright (C) 2026 Toitware ApS.

import artemis.service.containers show ContainerJob ContainerManager
import artemis.service.device show Device
import artemis.service.jobs show Job
import artemis.service.run.null-pin-trigger show NullPinTriggerManager
import artemis.service.run.null-watchdog show NullWatchdog
import artemis.service.scheduler show Scheduler
import artemis.service.storage show Storage
import expect show *
import log
import system.containers
import watchdog show WatchdogServiceClient
import watchdog.provider as watchdog

import .utils

/**
Tests that containers that are needed by a connection are critical, even if
  they are installed or updated while the device is running.

Otherwise, a firmware update stops them, which ends the connection it needs.
*/

main:
  (watchdog.WatchdogServiceProvider --system-watchdog=NullWatchdog).install
  client := (WatchdogServiceClient).open as WatchdogServiceClient
  dog := client.create "toit.io/artemis"

  connections := [
    { "type": "wifi", "ssid": "test" },
    { "type": "cellular", "requires": ["modem", "power"] },
  ]

  // The containers are there when the device starts.
  manager := create-manager dog
  manager.load { "connections": connections, "apps": {
    "modem": DESCRIPTION,
    "app": DESCRIPTION,
  }} {:}
  modem := manager.get --name="modem"
  expect-equals Job.RUNLEVEL-CRITICAL modem.runlevel
  expect-equals Job.RUNLEVEL-NORMAL (manager.get --name="app").runlevel

  // An update of the description keeps the container.
  manager.update modem DESCRIPTION
  expect-equals Job.RUNLEVEL-CRITICAL modem.runlevel

  // An update of the code uninstalls the old container and installs the new one.
  manager.uninstall modem
  install manager "modem"
  expect-equals Job.RUNLEVEL-CRITICAL (manager.get --name="modem").runlevel

  // A container that wasn't there before.
  install manager "power"
  expect-equals Job.RUNLEVEL-CRITICAL (manager.get --name="power").runlevel
  install manager "app2"
  expect-equals Job.RUNLEVEL-NORMAL (manager.get --name="app2").runlevel

  // The device doesn't have any containers when it starts.
  manager = create-manager dog
  manager.load { "connections": connections } {:}
  install manager "modem"
  expect-equals Job.RUNLEVEL-CRITICAL (manager.get --name="modem").runlevel

  // The watchdog provider would keep the process running.
  exit 0

DESCRIPTION ::= { "id": "$containers.current", "triggers": { "boot": 1 } }

create-manager dog -> ContainerManager:
  id := random-uuid
  device := Device
      --id=id
      --hardware-id=id
      --organization-id=id
      --firmware-state={:}
      --storage=Storage
  scheduler := Scheduler log.default device --watchdog=dog
  manager := ContainerManager log.default scheduler NullPinTriggerManager
  // The image of this test can't be uninstalled.
  manager.images-bundled_.add containers.current
  return manager

install manager/ContainerManager name/string -> none:
  manager.install
      manager.create
          --name=name
          --id=containers.current
          --state=null
          --description=DESCRIPTION
