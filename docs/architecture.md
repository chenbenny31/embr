# How embr moves a file

See the [system diagram](../README.md#architecture) for the two data paths. A transfer has three independent questions. Which bytes does the receiver need? How should those bytes move? When can each side reuse the memory holding them?

## From a command to a connection

1. [Push](../src/cli/push_cli.cpp) calls [`precompute_meta()`](../src/core/push.cpp) before it listens. On a cache miss it reads the source in parallel, computes one SHA-256 digest per 1 MiB chunk and writes the list beside the file. This needs a writable directory. Later pushes can reuse that list.
2. Push opens a listener and prints a [token](../src/util/token.hpp). Its first 16 hexadecimal characters encode the first eight bytes of SHA-256 over the concatenated chunk digests. If the sender has a certificate, a hyphen and a 32-character prefix of its SHA-256 digest follow.
3. [Pull](../src/cli/pull_cli.cpp) uses a supplied IPv4 address or resolves the first part of the token through a configured tracker. With QUIC and a full token, the client checks the certificate against the second part before requesting data. TCP ignores that part. The sender accepts one connection and has no receiver authentication.
4. Both commands pass a [`Transport`](../src/transport/transport.hpp) to the transfer logic. Each `push` serves one connection and exits.

The optional [HTTP tracker](../src/tracker/tracker_handlers.cpp) handles `POST /register`, `GET /resolve/:token` and `POST /unregister/:token`. Registration supplies a content token and sender port. The tracker normally records the address it observed. Lookup returns the address and port until the entry expires or is removed. There is no data relay.

### Source stability

The [hash cache](../src/core/hash.cpp) compares file size, modification time in nanoseconds and chunk count. It reads the stored chunk size but does not compare it. Replacing bytes while preserving those three fields can leave stale digests. Keep the source unchanged during preparation and transfer. If the receiver gets bytes that differ from the announced digest, it leaves that chunk unverified. A change after the corresponding bytes were sent can go undetected. A transfer does not take a snapshot of the source.

## Control and data planes

One ordered connection carries both types of traffic. The distinction is how [`run_push()`](../src/core/push.cpp) and [`run_pull()`](../src/core/pull.cpp) ask the transport to move the next bytes. The tracker has no role after address discovery.

| Operation | Control plane | Data plane |
| --- | --- | --- |
| Unit | One framed message, including its header | The exact byte range for one chunk |
| Send | `send_msg()` → `send_exact()` → `send()` | `send_file(fd, offset, len)` |
| Receive | `recv_msg()` → `recv_exact()` → `recv()` | `recv_file(fd, offset, len)` |
| [TCP](../src/transport/tcp_transport.cpp) | Socket `send()` and `recv()` | `sendfile()` at source and `splice()` through a pipe at destination |
| [QUIC](../src/transport/quic_transport.cpp) | Write or read bytes on the same ngtcp2 stream | Map the source range, encrypt the stream data and write decrypted bytes to a shared destination mapping |

The [message helpers](../src/core/protocol.cpp) encode the header before the payload. The exact I/O helpers handle short byte operations. For file data, each backend is responsible for finishing the entire range or throwing an error.

For example, after accepting a request for chunk 512, the sender writes a `CHUNK_HDR` containing 512 and then calls `send_file()` at offset 536,870,912. The receiver checks that the index matches its next request, derives the length from the file metadata, and calls `recv_file()` at the same offset. Only then does the verifier check the destination bytes against the corresponding digest in `FILE_META`.

## Wire protocol

TCP and QUIC carry the same ordered message sequence. QUIC uses one bidirectional stream. The [version 2 protocol](../src/core/protocol.hpp) prefixes each control message with six bytes. The first byte is the version, the next is the type and the remaining four encode the payload length. Multi-byte integers are big-endian. Control payloads are limited to 64 MiB.

| Type | Direction | Payload |
| --- | --- | --- |
| `0x01 HANDSHAKE` | Pull → push | 32-bit token length and token bytes. The current pull sends an empty field. |
| `0x02 FILE_META` | Push → pull | 64-bit file size, 32-bit name length, name, 32-bit chunk size, 32-bit count and one 32-byte digest per chunk. |
| `0x03 CHUNK_REQ` | Pull → push | 32-bit index of a needed chunk, starting at zero. |
| `0x04 CHUNK_HDR` | Push → pull | 32-bit index. The raw chunk bytes follow the control message. |
| `0x06 COMPLETE` | Pull → push | Empty. Ends the list of requests. |
| `0x07 ERROR` | Error reporting | Reason text. |

The protocol reserves `0x05` and defines `0x08 CANCEL`. The normal transfer loop uses neither. [Message parsing](../src/core/protocol.cpp) checks metadata before the receiver creates a file. A chunk’s length follows from its index and the announced file size. The final chunk can be shorter than 1 MiB.

The receiver sends the needed indices up front. The sender answers each request in order as it arrives. After checking all the chunks, the receiver makes one more request for each failed index on the same connection. It verifies the replacements and sends `COMPLETE` even if some still fail. This message ends the request list. Only the receiver knows whether the file passed verification. The receive-only benchmark skips verification and sends `COMPLETE` with the initial requests.

## Resume

[The receiver](../src/core/pull.cpp) has three starting points.

- **Resume a matching partial file.** The destination must have the expected size. A [partial record](../src/core/partial_file.cpp) beside it contains the first chunk’s 32-byte digest followed by a bitmap. The low bit of the first byte represents chunk zero. The receiver reads and hashes every marked chunk again against the new metadata. Any mismatch puts that chunk back on the request list.
- **Reuse a complete file.** Without usable resume state, a file of the right size can still match every hash. Pull then sends `COMPLETE` with no chunk requests and leaves the file alone.
- **Start fresh.** A sender-supplied filename must be new. An explicit `--out` path permits replacement. Pull sizes the file in advance and writes each chunk at its final offset.

After writing a chunk, pull submits it for verification. A matching result updates the [chunk map](../src/core/chunk_manager.cpp). Pull saves the map through a temporary file and rename, and removes it after all chunks pass. File length alone cannot establish that the transfer succeeded. A power failure can still lose dirty pages because completion does not include an `fsync`.

## TCP

[The TCP backend](../src/transport/tcp_transport.cpp) calls `sendfile` on the sender. The receiver uses two `splice` operations through a pipe that it reuses across chunks. The file payload stays in the kernel along this path. Computing hashes still reads file data in userspace.

Linux sizes the socket buffers by default. With `EMBR_TCP_SNDBUF=grow` on the sender, an accepted connection also checks for send-buffer pressure every 8 MiB while growth remains possible, even with diagnostics off. An increase requires all of the following.

- Linux has reached its `tcp_wmem` ceiling for the first increase, and the socket has no inherited send-buffer override.
- Two consecutive samples show the same limit, at least half of it charged, both congestion and peer windows larger than that limit, no unsent bytes and no outstanding retransmissions.
- Smoothed round-trip time stays within 25% of its minimum. At the decision point, the current delivery rate times that minimum must cover at least two thirds of the buffer.

Each qualifying step raises the effective limit to the next power of two, up to 32 MiB per connection. For example, a sender starting at 4 MiB can reach 8, 16 and then 32 MiB. Each step needs fresh evidence of pressure. Linux doubles the `SO_SNDBUF` request, so the final step requires `wmem_max` of at least 16 MiB. If counters are missing or the host limit is too low, embr stops trying to grow the buffer.

Setting `SO_SNDBUF` takes over send-buffer sizing for that connection. The limit is an allowance. Actual memory use and queueing delay can increase, and the limit stays in place if the path slows down. A future multi-client sender should also budget across sockets. The receive buffer and congestion control stay under kernel control.

## QUIC

[The client](../src/transport/quic_client.cpp) and [server](../src/transport/quic_server.cpp) set up ngtcp2 with wolfSSL, a ten-second handshake timeout and a 30-second idle timeout. The receiving client starts with 2 MiB of connection credit. As the application consumes bytes, the client returns connection credit and ngtcp2 can grow the window to 16 MiB. Stream credit is tracked separately. These windows govern outstanding bytes across chunks.

[The transport](../src/transport/quic_transport.cpp) offers pending stream data again when acknowledgments make space available. It updates ngtcp2’s pacing clock after sending. For a path that supports it, UDP segmentation offload (GSO) lets the sender submit up to 48 datagrams together. UDP generic receive offload (GRO) can return several datagrams in one read. The receiver processes a burst before sending acknowledgments. Each QUIC packet still gets its own authentication and decryption.

### Buffer ownership

The sender may still need the source bytes after Linux releases an encrypted packet. A move-only [`Buffer`](../src/core/protocol.hpp) carries either a heap allocation or a pointer, size and release callback. Moving the value transfers responsibility for cleanup. The transport decides when the owner can go away.

| Resource | Held by | Safe to release |
| --- | --- | --- |
| Control bytes and mapped source chunks | QUIC stream’s `unacked_` queue | ngtcp2 reports that the peer acknowledged the covered stream offsets. |
| Encrypted `SEND_ZC` batch | [Egress](../src/transport/quic_egress.cpp) slot in `inflight_` | The send completion is final, or the promised kernel notification has arrived. |

A completion marked `IORING_CQE_F_MORE` promises another event. The slot must stay alive until `IORING_CQE_F_NOTIF`. Releasing early would let the next batch overwrite memory the kernel can still read. An acknowledgment from the peer and a kernel release notification answer different questions.

The default sender can use `sendmsg` for small packets, when buffer registration or zero-copy support is unavailable, or when the first usage reports all indicate copying. It keeps the same QUIC connection. Even a successful zero-copy send still pays for packet construction, encryption and completions. See the [measurements](experiments.md#send_zc) and the [C++ ownership poster](../embr-poster.pdf).
