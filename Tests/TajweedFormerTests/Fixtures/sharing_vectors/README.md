# Sharing vectors (cross-SDK)

Byte copies of the contract's sharing_vectors/, the same bytes in contract release 4.0.5 (1.22.4) and contract
release 4.1.0 (1.23.6). Made by the contract's generator (its `--check` compares). The spec is the contract's
PLATFORM_CLIENT.md sections 9 and 10.

- `signing.json`: the deletion message (byte exact), a fixed P-256 key (test only, never use it), and
  signatures over each message (r||s and DER, base64url) that verify with its public key.
- `recovery.json`: recovery codes from fixed bytes, typed spellings and their normalised form, and the
  `recovery_hash` sent with the first session.
- `ogg/`: one session muxed from deterministic packets (see `expected.json` `about`): every SDK's muxer,
  fed those packets, writes these four segment files byte for byte, and the server accepts them as one
  complete session.
