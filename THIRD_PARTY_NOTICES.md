# Сторонние компоненты / Third-party notices

Код CallRecorder распространяется по лицензии MIT (файл `LICENSE`). Перечисленное ниже принадлежит своим авторам.
Исходников этих библиотек и файлов моделей в репозитории нет: библиотеки скачивает SwiftPM при сборке, модели
скачивает приложение по нажатию пользователя.

## Библиотеки в готовом приложении

Полные тексты лицензий сборка кладёт в `CallRecorder.app/Contents/Resources/Licenses`.

| Компонент | Версия | Авторы | Лицензия |
|---|---|---|---|
| [WhisperKit (argmax-oss-swift)](https://github.com/argmaxinc/argmax-oss-swift) | 1.1.1 | Copyright (c) 2024 argmax, inc. | MIT |
| [swift-transformers](https://github.com/huggingface/swift-transformers), изменённые части внутри WhisperKit | — | Copyright 2022 Hugging Face SAS | Apache-2.0 |
| [FluidAudio](https://github.com/FluidInference/FluidAudio) | 0.18.7 | Fluid Inference | Apache-2.0 |
| [fastcluster](https://danifold.net/fastcluster.html), внутри FluidAudio | — | © 2011 Daniel Müllner; © Google Inc. | BSD-2-Clause |
| [VBx](https://github.com/BUTSpeechFIT/VBx), внутри FluidAudio | — | Copyright 2021-2024 BUT Speech@FIT | Apache-2.0 |

[swift-argument-parser](https://github.com/apple/swift-argument-parser) (Apple Inc. and the Swift project authors, Apache-2.0)
скачивается вместе с WhisperKit, но в приложение не входит.

## Модели расшифровки

| Модель | Авторы | Лицензия |
|---|---|---|
| [whisperkit-coreml](https://huggingface.co/argmaxinc/whisperkit-coreml): Whisper в формате Core ML | OpenAI (Whisper), преобразование argmax, inc. | MIT |
| [whisper-large-v3](https://huggingface.co/openai/whisper-large-v3): токенизатор | OpenAI | Apache-2.0 |

## Модель разделения голосов

[speaker-diarization-coreml](https://huggingface.co/FluidInference/speaker-diarization-coreml), набор Community-1.
Лицензия [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

Авторы:

- **pyannote** — исходный конвейер [speaker-diarization-community-1](https://huggingface.co/pyannote/speaker-diarization-community-1);
- **WeSpeaker** — модель голосовых отпечатков, [wenet-e2e/wespeaker](https://github.com/wenet-e2e/wespeaker);
- **Brno University of Technology, BUT Speech@FIT** — параметры PLDA;
- **Fluid Inference** — преобразование в Core ML.

Файлы изменены по сравнению с исходными: Fluid Inference преобразовала компоненты PyTorch в Core ML, задала
фиксированные размеры входа, местами снизила точность хранения чисел и отделила подготовку признаков от модели отпечатков.
CallRecorder файлы модели не меняет. Вместе с моделью скачиваются её `LICENSE` и `NOTICE.md`.

The model files are modified Core ML conversions by Fluid Inference of the pyannote Community-1 pipeline,
including WeSpeaker embeddings and PLDA parameters by BUT Speech@FIT, licensed under CC BY 4.0.

Работы, на которых основана модель:

- Alexis Plaquet, Hervé Bredin. *Powerset multi-class cross entropy loss for neural speaker diarization*. Proc. INTERSPEECH 2023.
- Hongji Wang, Chengdong Liang, Shuai Wang, Zhengyang Chen, Binbin Zhang, Xu Xiang, Yanlei Deng, Yanmin Qian.
  *Wespeaker: A research and production oriented speaker embedding learning toolkit*. ICASSP 2023.
- Federico Landini, Ján Profant, Mireia Diez, Lukáš Burget. *Bayesian HMM clustering of x-vector sequences (VBx) in speaker
  diarization: theory, implementation and analysis on standard tasks*. Computer Speech & Language, 2022.
