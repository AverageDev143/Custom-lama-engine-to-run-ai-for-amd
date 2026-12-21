# Rust safety checks

This crate is a CI-only validation layer. It is not a replacement launcher, does not supervise llama-server.exe, and is not on the model inference path. The existing PowerShell/Python launcher and C++ llama.cpp server remain unchanged.

The tests exercise async deadlines, bounded concurrency and channels, idempotency-aware retry eligibility, request-size boundaries, circuit-breaker policy, and cancellation signaling.

Run locally:

```powershell
cargo test --manifest-path checks/rust/Cargo.toml
cargo clippy --manifest-path checks/rust/Cargo.toml --all-targets -- -D warnings
```

These tests validate reusable policies. They do not prove that a GPU driver, Vulkan device, model, or host machine cannot fail under load.
