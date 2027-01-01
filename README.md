# TeamWorkAI Chat

![License](https://img.shields.io/badge/license-GPL--3.0--only-blue.svg)
![Release](https://img.shields.io/github/v/release/fancyart3d/TeamWorkAIChat?label=release)
![Platform](https://img.shields.io/badge/platform-Windows%2010%2F11%20x64-0078D6.svg)
![LLM engine](https://img.shields.io/badge/LLM%20engine-llama.cpp%20%2B%20CUDA-512BD4.svg)

**A local multi-agent AI platform for Windows, powered by llama.cpp, GGUF models, and NVIDIA CUDA.**

TeamWorkAI Chat lets multiple locally hosted language models work on the same task in parallel. They generate independent responses, compare and challenge one another's conclusions through dialogue, and work toward a consolidated solution.

**Project website:** https://fancyart3d.com/teamworkai.htm  
**Current release:** TeamWorkAI Chat 3.6 — see [Releases](https://github.com/fancyart3d/TeamWorkAIChat/releases)  
**Source code:** this repository, folder `ps1/teamworkai_bin/`

## Screenshots

| | |
| --- | --- |
| ![Chat interface: two models answer the same task in parallel](docs/screenshots/teamworkai1.jpg) | ![Settings: workspace root and rule directories](docs/screenshots/teamworkai2.jpg) |
| ![Llama server tab: live telemetry of the llama-server router](docs/screenshots/teamworkai3.jpg) | ![Agent run: tool calls and model dialogue rounds](docs/screenshots/teamworkai4.jpg) |

*Chat interface with parallel model responses · Settings (workspace root, rule directories) · Llama server telemetry · Agent run with tool calls and model dialogue.*

## Features

- **Multi-agent collaboration:** multiple models independently analyze a task, discuss their responses, and work toward a consensus.
- **Information retrieval:** agents can search the Internet, the local computer, and available local-network resources.
- **Network control:** Internet access for agents can be enabled or disabled; additional isolation can be configured through Windows Firewall or a router.
- **Software development:** code analysis, generation, modification, and verification using language models and connected tools.
- **Autodesk Maya integration:** interaction with Maya's GUI and scene objects, plus Python execution through Maya's built-in interpreter.
- **C++ build workflows:** with a configured compiler, source code can be compiled into libraries, Maya plugins, and executables (DLL/MLL/EXE).
- **Visual analysis:** image-capable models can inspect screenshots of applications, web pages, and user interfaces and visually verify results.
- **External integrations:** applications and services can connect through the OpenAI-compatible API.
- **Local-first processing:** during local processing, source code, documents, prompts, and model outputs remain in the user's computing environment.

## Architecture

The documented Windows setup consists of three interacting processes:

| Component | Process / endpoint | Responsibility |
| --- | --- | --- |
| **Router** | `llama-server.exe`, port `8080` | Loads GGUF models using presets from `TeamWorkAI_models.ini` and exposes the OpenAI-compatible API, including `/v1/chat/completions`. |
| **Chat server** | `TeamWorkAI.Chat.ps1`, port `8090` | Provides the browser-based chat interface and stores session and layout data. |
| **Runner** | `TeamWorkAI.ps1` | Orchestrates task execution, manages waiting requests, and opens the chat interface. |

The model router uses llama.cpp. Depending on the selected model and build, configuration can include CUDA offload, reasoning options, Flash Attention, MTP draft models, sampling parameters, KV-cache types, and context-size settings. Vision support can be enabled for compatible workflows with an `mmproj` file.

The router API is configured for local use at `http://127.0.0.1:8080/v1`; the chat interface is available at `http://127.0.0.1:8090/`.

## Technology stack

- Windows PowerShell 5.1+
- Windows BAT / cmd.exe
- [llama.cpp](https://github.com/ggml-org/llama.cpp)
- GGUF language models
- NVIDIA CUDA
- OpenAI-compatible HTTP API
- HTML and JavaScript
- Python integration for Autodesk Maya

## Requirements

The project website documents this target environment:

- Windows 10/11, x64.
- NVIDIA GPU with CUDA support, Compute Capability 7.0 or newer.
- PowerShell 5.1 or newer.
- A modern web browser.
- Approximately 32 GB of system RAM.
- Approximately 30 GB of disk space for GGUF models, plus approximately 1 GB for llama.cpp.

These are baseline figures from the project documentation, not a guarantee that every model or context size will fit in GPU memory. Actual requirements depend on the model architecture and quantization, context size, available VRAM/RAM, and GPU/CPU offload settings.

## Distribution and source code

The complete set of scripts is stored in this repository under `ps1/teamworkai_bin/`. It is the same `teamworkai_bin` package that is distributed through the project website and the [Releases](https://github.com/fancyart3d/TeamWorkAIChat/releases) page:

| File | Purpose |
| --- | --- |
| `TeamWorkAI.ps1` | Main runner and task orchestrator. |
| `TeamWorkAI.Chat.ps1` | Chat server and web interface. |
| `TeamWorkAI.Run.ps1` | Runner wrapper. |
| `TeamWorkAI.Maya.ps1` | Autodesk Maya integration. |
| `TeamWorkAI.ChatBridge.ps1` | Bridge between chat and external processes. |
| `TeamWorkAI Search.ps1` | Search module. |
| `maya_help_probe.py` | Maya help/probing utility. |
| `TeamWorkAI_models.ini` | llama-server model presets. |
| `TeamWorkAI.bat` | Standalone runner launcher. |
| `TeamWorkAI_start.bat` | Starts the router, chat server, and runner. |
| `TeamWorkAI_stop.bat` | Stops the process chain. |
| `TeamWorkAI_router.bat` | Starts the router separately for debugging. |
| `TeamWorkAI.Chat.bat` | Starts the chat server separately. |
| `TeamWorkAI_brief_and_install.txt` | Full description and installation instructions (English and Russian). |

The scripts must keep the documented layout: the BAT files derive the workspace root as two levels above their own location, so the folder has to stay at `<root>\ps1\teamworkai_bin\`.

## Installation outline

1. Download the current release from [Releases](https://github.com/fancyart3d/TeamWorkAIChat/releases) or from the [project website](https://fancyart3d.com/teamworkai.htm).
2. Unpack the `teamworkai_bin` folder under the workspace root, following the documented layout: `<root>\ps1\teamworkai_bin\`.
3. Download a Windows CUDA build of llama.cpp and locate `llama-server.exe`.
4. Download compatible GGUF model files and, where configured, MTP draft models.
5. Set the llama.cpp executable and model paths in the BAT files and `TeamWorkAI_models.ini`.
6. Launch the complete process chain with `TeamWorkAI_start.bat`. Use `TeamWorkAI_router.bat` to run the model router separately for debugging.
7. Stop the process chain with `TeamWorkAI_stop.bat`.

The documented working-data directory is `<root>\tmp\teamworkai\`. It stores session/layout data and logs.

For the full, version-specific installation instructions, model list, and configuration details, use the [project website](https://fancyart3d.com/teamworkai.htm) or the file `TeamWorkAI_brief_and_install.txt` from the package.

## Security

- Keep credentials and private access tokens out of source code and Git history.
- Review API authentication, network binding, CORS, and firewall rules before exposing a service beyond localhost.
- Download model weights and third-party tools from trusted sources.
- Check the license terms of each model and dependency before redistributing it.

## Contributing

Bug reports and pull requests are welcome at https://github.com/fancyart3d/TeamWorkAIChat. Please do not include credentials, API keys, or private model files in issues, pull requests, or commits.

## Copyright and license

Copyright (c) 2026 Roman Larionov (FancyArt3D).

This project is licensed under the **GNU General Public License v3.0 only (GPL-3.0-only)**. See the [LICENSE](LICENSE) file for the complete license text.

The GPL allows commercial use, sale, modification, and redistribution, subject to its conditions. When distributing covered modified versions, the GPL's copyleft and corresponding-source requirements apply. Third-party dependencies and model weights are governed by their own licenses.

Contributions from third parties remain subject to their contributors' copyright. A separate Contributor License Agreement (CLA) has not yet been established; do not assume that submitting a contribution grants the project owner separate rights to distribute that contribution under proprietary terms.

---

## Русский

**TeamWorkAI Chat** — локальная мультиагентная AI-платформа для Windows на базе llama.cpp, GGUF-моделей и NVIDIA CUDA.

Несколько локально запущенных языковых моделей одновременно работают над одной задачей: формируют независимые ответы, сравнивают и оспаривают выводы друг друга в диалоге и стремятся выработать согласованное решение.

**Сайт проекта:** https://fancyart3d.com/teamworkai.htm  
**Актуальный релиз:** TeamWorkAI Chat 3.6 — см. [Releases](https://github.com/fancyart3d/TeamWorkAIChat/releases)  
**Исходный код:** этот репозиторий, папка `ps1/teamworkai_bin/`

### Возможности

- Совместная работа нескольких моделей над одной задачей.
- Поиск в интернете, на локальном компьютере и в доступных ресурсах локальной сети.
- Управление доступом агентов к интернету, включая возможность дополнительной изоляции через Windows Firewall или роутер.
- Анализ, написание, изменение и проверка программного кода.
- Интеграция с Autodesk Maya: работа с GUI и объектами сцены, выполнение Python через встроенный интерпретатор Maya.
- Сборка C++ библиотек, Maya-плагинов и исполняемых файлов DLL/MLL/EXE при наличии настроенного компилятора.
- Анализ скриншотов и визуальная проверка результатов с помощью моделей с поддержкой изображений.
- Подключение внешних приложений и сервисов через OpenAI-совместимый API.
- Локальная обработка данных: исходный код, документы, запросы и результаты моделей могут оставаться в собственной вычислительной среде.

### Архитектура

Система состоит из трёх взаимодействующих процессов:

- **Router** — `llama-server.exe`, порт `8080`: загрузка GGUF-моделей по пресетам `TeamWorkAI_models.ini`, OpenAI-совместимый API.
- **Chat server** — `TeamWorkAI.Chat.ps1`, порт `8090`: браузерный чат с сохранением сессий и настроек интерфейса.
- **Runner** — `TeamWorkAI.ps1`: оркестрация выполнения задач, управление запросами и запуск интерфейса чата.

Технологический стек: PowerShell 5.1+, BAT/cmd.exe, llama.cpp, GGUF, NVIDIA CUDA, OpenAI-compatible API, HTML/JavaScript и Python-интеграция Autodesk Maya.

### Системные требования

Windows 10/11 x64, NVIDIA GPU с CUDA (Compute Capability 7.0+), PowerShell 5.1+, веб-браузер, ориентировочно 32 ГБ RAM и 30 ГБ дискового пространства для GGUF-моделей плюс около 1 ГБ для llama.cpp. Фактические требования зависят от модели, контекста и распределения вычислений между GPU и CPU.

### Установка

Полный набор скриптов находится в папке `ps1/teamworkai_bin/` этого репозитория — он совпадает с дистрибутивом `teamworkai_bin` с сайта проекта. Распакуйте папку по схеме `<root>\ps1\teamworkai_bin\`, укажите пути к llama.cpp и GGUF-моделям в BAT-файлах и `TeamWorkAI_models.ini`, затем запустите `TeamWorkAI_start.bat`.

Полная инструкция, актуальный дистрибутив TeamWorkAI Chat 3.6, список моделей и параметры конфигурации находятся на [официальной странице проекта](https://fancyart3d.com/teamworkai.htm) и в файле `TeamWorkAI_brief_and_install.txt`.
