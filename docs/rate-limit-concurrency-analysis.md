# 限流与并发配置分析（审核意见 P1-4）

分析时间：2026-12-21
对象：LiteLLM 虚拟 Key 限流默认值、Ollama 并发模型、DSH 直连竞争

## 1. TPM=200000 与 max_input_tokens=480000 是否冲突？

**结论：存在语义冲突，但属于"软冲突"，需明确取舍。**

- `create-key.sh` 默认 `TPM=200000`（每分钟 token 配额）。
- `config/litellm.yaml` 中 qwen4 的 `max_input_tokens=480000`。
- **冲突点**：单个长上下文请求的 prompt 即可达 480K token，**一次请求就超过 TPM 配额 2.4 倍**。
  LiteLLM 的 TPM 限流按"滚动窗口内累计 token"计算，单个超大请求会：
  - 要么被直接拒绝（429），如果 LiteLLM 在请求前预估 token；
  - 要么放行但立即耗尽该分钟配额，后续请求全部 429。
- **实际影响**：对"长上下文专用 Key"这是误伤；对"短请求高频 Key"这是合理保护。

### 建议（未擅自改 Ollama，仅调整 Key 签发策略）
- 短请求/通用 Key：保持 `TPM=200000`、`max_parallel=1`。
- 长上下文 Key：签发时显式调高 TPM（如 `TPM=2000000`）或按需关闭 TPM 限制，
  并在 `max_input_tokens` 内控制。**签发命令已支持自定义 TPM 参数**：
  `make key-create` → 传 TPM。
- 不建议在 LiteLLM 全局放宽——那会失去对公网算力的保护。

## 2. 全局并发限制

- Ollama `NUM_PARALLEL=1`：同一时刻只处理一个请求（硬串行）。
- LiteLLM 虚拟 Key 默认 `max_parallel=1`：单 Key 并发 1。
- **但多个不同 Key 之间没有全局并发闸门**：若签发 N 个 Key 且各自 max_parallel=1，
  理论上可有 N 个请求同时打到 Ollama，由 Ollama 排队串行执行。
- 风险：公网多 Key 并发会把 Ollama 队列打满，**挤占 DSH 直连会话**（见下）。

### 建议
- 初期只签发少量 Key，每个 `max_parallel=1`。
- 若需全局闸门，可在 LiteLLM 用 `max_parallel_requests`（全局）或 router 层限制；
  当前未配置，列为可选增强。

## 3. DSH 直连与网关的竞争（关键）

- **DSH 当前直连 Ollama**：`baseURL: http://192.168.10.239:11434/v1`（cordis.patch.yml）。
- **网关也连同一个 Ollama**：`OLLAMA_API_BASE=http://host.docker.internal:11434`。
- 两者共享同一个 Ollama 实例（NUM_PARALLEL=1）：
  - DSH 的长上下文会话（本会话即数十万 token）正占用 Ollama 时，
    网关请求需排队；反之网关请求也会打断 DSH 的 KV Cache 复用节奏。
  - **这是物理资源竞争，不是配置能完全隔离的**（除非独立 GPU/实例）。

### 缓解策略（不修改 Ollama 配置，遵守约束）
1. **网关侧低并发**：虚拟 Key `max_parallel=1`，避免网关主动争抢。
2. **DSH 保持直连**：DSH 不走网关（当前架构即如此），减少一跳；
   网关主要服务"外部 Agent / 公网调用方"。
3. **错峰**：长上下文压测（512K）安排在 DSH 空闲时（用户授权后）。
4. **监控**：`make diagnose` 可看 Ollama 队列与 GPU 占用，发现竞争及时介入。

## 4. 是否修改了 Ollama 配置？

**没有。** 本分析仅调整 LiteLLM Key 签发默认值建议，未触碰：
- OLLAMA_NUM_PARALLEL（保持 1）
- OLLAMA_CONTEXT_LENGTH（保持 524288）
- KV Cache / CUDA / 模型 / systemd（全部未动）

符合审核意见"不要未经授权改变 Ollama 配置"。

## 5. 待用户决策

- 是否为长上下文场景单独签发高 TPM Key？（建议：是，按需签发）
- 是否需要 LiteLLM 全局并发闸门？（建议：初期不需要，Key 级 max_parallel=1 足够）
- DSH 是否长期保持直连，还是未来切到网关统一入口？（影响竞争模型）