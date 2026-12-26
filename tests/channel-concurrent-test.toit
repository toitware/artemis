// Copyright (C) 2026 Toitware ApS.

import expect show *
import monitor
import system.services

import artemis-pkg.artemis

import .channel-test show TestServiceProvider

/**
Tests that containers can open and close the same channel at the same time.

This is typical when a device boots, and one container sends to another one.
*/

main:
  provider := TestServiceProvider
  provider.install
  spawn:: test
  // Uninstall after waiting for the first client to connect
  // and the last client to disconnect.
  provider.uninstall --wait

test:
  test-open-together
  test-one-receiver
  test-open-while-closing

run-together lambdas/List -> none:
  done := monitor.Semaphore
  errors := []
  lambdas.do: | lambda/Lambda |
    task::
      exception := catch: lambda.call
      if exception: errors.add exception
      done.up
  with-timeout --ms=10_000: lambdas.size.repeat: done.down
  expect-list-equals [] errors

test-open-together:
  sender/artemis.Channel? := null
  receiver/artemis.Channel? := null
  run-together [
    :: receiver = artemis.Channel.open --topic="together" --receive,
    :: sender = artemis.Channel.open --topic="together",
  ]
  sender.send #[1, 2, 3]
  expect-bytes-equal #[1, 2, 3] receiver.receive
  receiver.acknowledge
  sender.close
  receiver.close

test-one-receiver:
  receivers := []
  refused := 0
  run-together
      List 2: ::
        exception := catch:
          receivers.add (artemis.Channel.open --topic="receiver" --receive)
        if exception:
          expect-equals "ALREADY_IN_USE" exception
          refused++
  expect-equals 1 receivers.size
  expect-equals 1 refused
  receivers.first.close
  // The topic can be received again.
  (artemis.Channel.open --topic="receiver" --receive).close

test-open-while-closing:
  // Open at different moments while the last user closes the channel.
  20.repeat: | yields/int |
    old := artemis.Channel.open --topic="closing"
    channel/artemis.Channel? := null
    run-together [
      :: old.close,
      ::
        yields.repeat: yield
        channel = artemis.Channel.open --topic="closing",
    ]
    channel.send #[yields]
    channel.close
