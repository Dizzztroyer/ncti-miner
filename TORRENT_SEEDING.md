# Private Model Torrent Seeding

Use this procedure when a Vast host has poor access to Hugging Face or GitHub.
The worker requires the original `Qwen/Qwen3-8B` safetensors files, not GGUF or
quantized replacements.

## Prepare the model

The seed directory must contain the complete model directory, including all five
`model-*.safetensors` files, `config.json`, `model.safetensors.index.json`, and
the tokenizer files.

Verify the shards before creating a torrent:

```bash
cd /path/to/qwen3-8b-seed
sha256sum model-*.safetensors
```

## Create and seed a private torrent

```bash
mktorrent -p -l 22 \
  -a udp://tracker.opentrackr.org:1337/announce \
  -o qwen3-8b-private.torrent qwen3-8b-seed

transmission-cli -m -w /path/containing/qwen3-8b-seed \
  -p 51413 -u 20000 qwen3-8b-private.torrent
```

`-p` marks the torrent private, which disables DHT and peer exchange. Share the
`.torrent` only with the intended Vast worker. The seeder needs a reachable TCP
and UDP port `51413`; confirm it from an external port checker before renting a
GPU. UPnP/NAT-PMP is preferred. If it is unavailable, forward TCP and UDP
`51413` on the router and permit TCP/UDP `51413` through the local firewall.

## Download on Vast

Install `transmission-cli`, add the private `.torrent`, and keep the target
directory as `/models`. The torrent creates `/models/qwen3-8b-seed`; rename it
to `/models/qwen3-8b` only after it reports 100% complete. Verify the five
shards again before starting vLLM.
