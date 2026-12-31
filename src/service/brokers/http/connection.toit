// Copyright (C) 2022 Toitware ApS. All rights reserved.

import encoding.json
import encoding.base64
import http
import net
import reader show Reader
import system.storage
import ....shared.server-config show ServerConfigHttp

class HttpConnection_:
  client_/http.Client? := null
  config_/ServerConfigHttp
  network_/net.Interface

  constructor .network_ .config_:
    config_.install-root-certificates
    create-fresh-client_

  create-fresh-client_ -> none:
    if client_:
      client_.close
      client_ = null

    if config_.use-tls or config_.root-certificate-ders:
      client_ = http.Client.tls network_ --security-store=HttpSecurityStore_
    else:
      client_ = http.Client network_

  is-closed -> bool:
    return client_ == null

  close:
    if not client_: return
    client_.close
    client_ = null

  send-request command/int data/Map -> any:
    send-request command data: | reader/Reader |
      return json.decode-stream reader
    unreachable

  /**
  Sends a request and calls the $block with the body of the response.

  The $response-timeout limits the time until the response starts, and the time
    to read what the $block leaves of it. The time that is spent in the $block
    isn't limited.
  */
  send-request command/int data/Map -> none
      --expected-status/int?=null
      --response-timeout/Duration?=null
      [block]:
    encoded := #[command] + (json.encode data)
    request-headers/http.Headers? := null
    if config_.device-headers:
      request-headers = http.Headers
      config_.device-headers.do: | key value |
        request-headers.add key value

    body/Reader? := null
    status/int := -1
    response/http.Response? := null

    try:
      with-timeout response-timeout:
        MAX-ATTEMPTS ::= 3
        for i := 0; i < MAX-ATTEMPTS; i++:
          if i != 0:
            // We are retrying. Create a fresh client.
            create-fresh-client_

          response = client_.post encoded
              --host=config_.host
              --port=config_.port
              --path=config_.path
              --headers=request-headers
          body = response.body
          status = response.status-code

          // Cloudflare frequently rejects our requests with a 502, 520 or 546, which
          // we retry a few times to see if it was a temporary issue.
          // If it's not one of these, we are done.
          if status != http.STATUS-BAD-GATEWAY and status != 520 and status != 546:
            break
    finally: | is-exception _ |
      // The response could still arrive. Make sure that the next request
      // doesn't mistake it for its own.
      if is-exception: catch: create-fresh-client_

    is-in-block := false
    try:
      if status == http.STATUS-IM-A-TEAPOT:
        decoded := with-timeout response-timeout: json.decode-stream body
        throw "Broker error: $decoded"
      if expected-status and expected-status != status:
        throw "Unexpected status: $status"
      if status == http.STATUS-NOT-FOUND: throw "Not found"
      if not 200 <= status < 300: throw "Unexpected status: $status"
      is-in-block = true
      block.call body
    finally: | is-exception _ |
      if is-exception and is-in-block:
        // The block may have given up because the data doesn't arrive. Don't
        // wait for the rest of it.
        catch: create-fresh-client_
      else:
        exception := catch: with-timeout response-timeout: response.body.drain
        // The next request would wait for the rest of this response.
        if exception: catch: create-fresh-client_

class HttpSecurityStore_ extends http.SecurityStore:
  // We store the cached session data in RTC memory. This means that
  // it survives deep sleeps, but that any loss of power or firmware
  // update will clear it.
  static bucket ::= storage.Bucket.open --ram "toit.io/artemis/tls"

  store-session-data host/string port/int data/ByteArray -> none:
    bucket[key_ host port] = data

  delete-session-data host/string port/int -> none:
    bucket.remove (key_ host port)

  retrieve-session-data host/string port/int -> ByteArray?:
    return bucket.get (key_ host port)

  key_ host/string port/int -> string:
    return "$host:$port"
