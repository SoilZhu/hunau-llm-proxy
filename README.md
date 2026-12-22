# hunau-llm-proxy

把湖南农业大学本地部署的 LLM[（https://deepseek.hunau.edu.cn)](https://deepseek.hunau.edu.cn)套成 OpenAI `/v1` 接口，支持直连 / WebVPN 自动切换。

模型名：`hunau-llm`。

依赖 `chilleast_core` 做登录和 WebVPN 代理。

本仓库不是 ChillEast 项目的一部分。

![GUI 界面](docs/gui-overview.png)

## 运行

不懂命令行？去 [Releases](https://github.com/SoilZhu/hunau-llm-proxy/releases) 下载安装包。

## 模型实测限制

- 虽然该平台叫“湖南农业大学 DeepSeek 平台”，但实测模型是 `Qwen`
- 上下文约大 **30K–32K tokens**，默认滑动窗口
- 单条 `query` 大约 **65K 字符**
- 单次输出大概 **2.7K–4.6K 字符**，长代码会截断
- 只支持发纯文本（发图片会报 `400`）
- `temperature`、`top_p`、`max_tokens` 参数上游不支持，会被直接忽略

参数表和压测脚本见 [proxy/README.md](proxy/README.md)。

## 目录

- `proxy/` — 纯 Dart 代理和命令行入口
- `gui/` — Flutter Desktop 界面（记住密码走系统钥匙串，配置在 `~/.config/hunau-llm-proxy/`）

## 构建

拉取代码：

```bash
git clone https://github.com/SoilZhu/hunau-llm-proxy.git
cd hunau-llm-proxy
```

### 命令行（`proxy/`）

Linux / macOS：

```bash
cd proxy
dart pub get
HUNAU_LLM_USERNAME=学号 HUNAU_LLM_PASSWORD=密码 dart run bin/server.dart --api-key sk-local

# 编译单文件
dart compile exe bin/server.dart -o hunau-llm-proxy
```

Windows（PowerShell）：

```powershell
cd proxy
dart pub get
$env:HUNAU_LLM_USERNAME="学号"; $env:HUNAU_LLM_PASSWORD="密码"
dart run bin/server.dart --api-key sk-local

# 编译单文件
dart compile exe bin/server.dart -o hunau-llm-proxy.exe
```

### GUI（`gui/`）

```bash
cd gui
flutter pub get

# Linux（需安装 clang）
flutter run -d linux

# macOS
flutter run -d macos

# Windows
flutter run -d windows
```

打包发布版：

```bash
flutter build linux --release
flutter build macos --release
flutter build windows --release
```

## 接入（OpenAI 兼容格式）

- Base URL：`http://127.0.0.1:8787/v1`
- Model：`hunau-llm`
- API Key：和设的 `--api-key` 一致

```python
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:8787/v1", api_key="sk-local")
resp = client.chat.completions.create(
    model="hunau-llm",
    messages=[{"role": "user", "content": "你好"}],
)
print(resp.choices[0].message.content)
```

## 许可

[GPL-3.0](LICENSE)
