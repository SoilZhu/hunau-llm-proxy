# proxy

`hunau-llm-proxy` 的核心服务，纯 Dart + `dart:io`，没额外运行时依赖。

## 做了哪些事

- 默认优先直连，校外遇到 HTTP 483 自动切 WebVPN，401 自动重新拿 Dify token
- 默认 `reuse` 模式，会复用 Dify 的 `conversation_id`，只发增量消息，省掉单条 65K 的限制；`usage.prompt_tokens` 仍按完整消息估算，免得客户端进度条归零
- 用 prompt 模拟 `tools` / `tool_calls`，顺手校验必填参数；输出被截断时会自动在原会话续写（默认最多 5 次）
- 拆分 `<think>...</think>` 到 `reasoning_content`
- 空流和 5xx 会在发 SSE 头之前重试，真失败了返回正常的 HTTP 错误码
- 超过字符预算会先头尾截断太长的 `tool` 输出，再丢最老的非 system 消息

## 接口

- `GET /health`
- `GET /v1/models`
- `GET /v1/models/{id}`
- `POST /v1/chat/completions`

## 参数

| 参数 | 环境变量 | 默认 | 说明 |
| --- | --- | --- | --- |
| `--host` | `PROXY_HOST` | `127.0.0.1` | 局域网共享改成 `0.0.0.0` |
| `--port` | `PROXY_PORT` | `8787` | 端口 |
| `--mode` | `PROXY_MODE` | `auto` | `auto` / `direct` / `webvpn` |
| `--conversation-mode` | `PROXY_CONVERSATION_MODE` | `reuse` | `reuse` / `stateless` |
| `--api-key` | `PROXY_API_KEY` | 无 | 不设就不校验 |
| `--max-concurrency` | `PROXY_MAX_CONCURRENCY` | `4` | 并发数 |
| `--max-query-chars` | `PROXY_MAX_QUERY_CHARS` | `58000` | 单条字符上限 |
| `--max-tool-result-chars` | `PROXY_MAX_TOOL_RESULT_CHARS` | `8000` | 超预算时单条工具输出上限 |
| `--max-empty-retries` | `PROXY_MAX_EMPTY_RETRIES` | `2` | 空流/5xx 重试次数，上游抽风时可以开到 `5` |
| `--max-continuations` | `PROXY_MAX_CONTINUATIONS` | `5` | 截断自动续写次数，`0` 关闭 |
| `--no-think-split` | — | — | 不拆 `<think>` |
| `--no-tool-emulation` | — | — | 不模拟 `tools` |
| `--session-file` | `HUNAU_LLM_SESSION_FILE` | `~/.config/hunau-llm-proxy/session.json` | Cookie 缓存文件 |

账号凭据按 `--username`/`--password` → `HUNAU_LLM_USERNAME`/`HUNAU_LLM_PASSWORD` → 系统 keyring → 旧 Cookie 的顺序找。

## 压测

```bash
python3 tools/bench_context.py --api-key sk-local --chunk-chars 8000 --max-rounds 40 --lang en
```

结果落在 `bench_out/`。

## 测试

```bash
dart analyze --fatal-infos
dart test
```
