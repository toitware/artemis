// Copyright (C) 2026 Toitware ApS.

import artemis.cli.broker show Broker
import artemis.cli.pod-specification show BootTrigger
import artemis.service.containers show Triggers
import expect show *

import .utils

/**
Tests that the device understands the container descriptions of the CLI.
*/

main:
  // Containers without triggers. These only run if something else starts them.
  [null, []].do: | cli-triggers/List? |
    triggers := Triggers.from-description (description-triggers cli-triggers)
    expect-equals [] triggers.to-encoded-list
    expect-not triggers.has-gpio-pin-triggers
    expect-not triggers.has-touch-triggers

  triggers := Triggers.from-description (description-triggers [BootTrigger])
  expect triggers.trigger-boot
  expect-not triggers.trigger-install

description-triggers cli-triggers/List? -> Map?:
  description := Broker.build-container-description_
      --id=random-uuid
      --arguments=null
      --background=false
      --critical=false
      --runlevel=null
      --triggers=cli-triggers
  return description.get "triggers"
