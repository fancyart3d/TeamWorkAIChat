# TeamWorkAI

**A local multi-agent AI platform for Windows.**

TeamWorkAI coordinates multiple locally hosted language models to work on the same task. Models can produce independent answers, compare and challenge one another's conclusions, and work toward a consolidated result.

Project website: https://fancyart3d.com/teamworkai.htm

## Overview

TeamWorkAI is designed to run on your own Windows computer with GGUF models served by [llama.cpp](https://github.com/ggml-org/llama.cpp) and NVIDIA CUDA. Its workflow combines model routing, task orchestration, a browser-based chat interface, and integrations with local tools.

Depending on the configured models and tools, workflows can include:

- Multi-model collaboration and comparison of independent responses.
- Internet, local-computer, and local-network information retrieval.
- Software development and code-oriented tasks.
- Autodesk Maya integration through PowerShell and Python.
- Text and image-oriented workflows.
- OpenAI-compatible API integration.
- Local execution in which prompts, documents, source code, and model outputs can remain within the user's environment.

Network access and local processing depend on the selected configuration. Internet access can be disabled for workflows that must remain isolated.

## Architecture

The published setup is organized around three main processes:

| Component | Role |
| --- | --- |
| **Router** | Runs `llama-server.exe`, loads configured GGUF models, and exposes an OpenAI-compatible API endpoint at `/v1/chat/completions`. |
| **Chat server** | `TeamWorkAI.Chat.ps1` provides the browser-based chat interface and session/layout handling. |
| **Runner** | `TeamWorkAI.ps1` coordinates tasks, manages requests, and launches the chat interface when needed. |

Model and server options are configured through `TeamWorkAI_models.ini`. The documented setup uses llama.cpp features such as CUDA acceleration, Flash Attention, context and KV-cache settings, reasoning options, and optional draft-model configuration. Actual performance and context capacity depend on the hardware, model, and configuration.

## Requirements

The project website lists the following target environment:

- Windows 10/11, x64.
- NVIDIA GPU with CUDA support (Compute Capability 7.0 or newer).
- PowerShell 5.1 or newer.
- A web browser.
- Approximately 32 GB of system RAM as a recommended baseline.
- Approximately 30 GB of disk space for model files, plus approximately 1 GB for llama.cpp binaries.

These are indicative requirements, not a guarantee that every model will fit in GPU memory. Larger models and context sizes may require additional VRAM, system RAM, and disk space.

## Project files

The distribution described on the project website includes these files:

| File | Purpose |
| --- | --- |
| `TeamWorkAI.ps1` | Main runner and task orchestrator. |
| `TeamWorkAI.Chat.ps1` | Chat server and web interface. |
| `TeamWorkAI.Run.ps1` | Runner wrapper. |
| `TeamWorkAI.Maya.ps1` | Autodesk Maya integration. |
| `TeamWorkAI.ChatBridge.ps1` | Chat and external-process bridge. |
| `TeamWorkAI Search.ps1` | Search module. |
| `maya_help_probe.py` | Maya help/probing utility. |
| `TeamWorkAI_models.ini` | Model and server presets. |
| `TeamWorkAI.bat`, `TeamWorkAI_start.bat`, `TeamWorkAI_stop.bat` | Main launch and stop scripts. |
| `TeamWorkAI_router.bat`, `TeamWorkAI.Chat.bat` | Router and chat launch scripts. |

The repository is being prepared as the source-code home for the project. The website's distribution-folder listing is a reference to the published package; it does not mean that all of these files or third-party components are already present in this repository.

## Installation and configuration

The exact installation procedure depends on the version of the source files and the llama.cpp build being used. The project website documents a typical installation folder:

```text
<root>\\ps1\\teamworkai_bin\\
```

A separate working-data folder is recommended:

```text
<root>\\tmp\\teamworkai\\
```

Download and configure llama.cpp and the desired GGUF models separately. Review each model's license and redistribution terms before sharing model files. Do not assume that model weights, CUDA components, or other third-party dependencies may be redistributed with TeamWorkAI.

For current project information and the published package, see:
https://fancyart3d.com/teamworkai.htm

## Security

- Keep API keys, passwords, access tokens, and other credentials out of source files and Git history.
- Use locally managed secrets or environment-specific configuration for credentials.
- Review network binding, CORS, and firewall settings before exposing any endpoint beyond localhost.
- Treat downloaded models, scripts, and external tools as third-party code and verify their provenance.

## License

A repository license has not yet been specified. Until a license file is added, do not assume that the source code is available for reuse, modification, or redistribution. Third-party components and model files remain subject to their own licenses.

---

## Русский

**TeamWorkAI** — локальная multi-agent AI-платформа для Windows. Она позволяет нескольким локально запущенным языковым моделям параллельно работать над одной задачей, сравнивать независимые ответы, оспаривать выводы и формировать общий результат.

В основе описанной архитектуры — `llama.cpp`, GGUF-модели и NVIDIA CUDA. Система включает маршрутизатор моделей, сервер браузерного чата, исполнитель задач, поиск, интеграцию с Autodesk Maya и подключение локальных инструментов.

Основные сценарии: совместная работа моделей, поиск информации в интернете и локальной сети, разработка программного обеспечения, работа с текстом и изображениями, а также интеграция с Maya через PowerShell и Python.

Подробности, актуальная сборка и инструкции: https://fancyart3d.com/teamworkai.htm

