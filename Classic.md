# Classic для iOS 16.1 и 17.0

Это отдельная сборка на Mac. Основной компилятор на iPhone работает как раньше. В карточке игры раскрой диапазон, выбери Classic и передай код. На Mac нужна отдельная папка с исходной игрой. Код не содержит игру или ключи.

Используется [ветка совместимости nxnative](https://github.com/widmonstertony/nxnative/tree/2e72ad2ad02848d399e5f3789f0da551711fbb40) с консервативным профилем a10x. A11 не проверен. Нижняя граница системы задаёт версию плеера. Верхняя граница и чипы не ограничивают установку. На iOS 16.0 запуск невозможен.

## Подготовка

Нужны Mac с Apple Silicon, macOS 26.6+, Xcode 27+ с платформой iOS, Homebrew и Python arm64 3.12+. В каталоге репозитория выполни

```sh
xcodebuild -downloadComponent MetalToolchain
brew install xcodegen zstd glslang
python3 -m venv ~/.nxclassic
source ~/.nxclassic/bin/activate
python3 -m pip install lz4 'capstone>=5,<6' fonttools nsz zbic "backports.zstd; python_version < '3.14'"
```

## Экспорт

Подставь код из приложения и путь к своей папке с игрой. Для распакованной игры убери параметр --keys вместе с путём. Храни файлы игры и ключи вне Git.

```sh
source ~/.nxclassic/bin/activate
python3 Build/classic.py nx1-11-13-16-17 "$HOME/Games/MyGame" --keys "$HOME/Keys/prod.keys" --output "$HOME/Desktop/Classic.ipa"
```

Скрипт скачивает зафиксированную версию исходников в отдельный временный каталог, запускает сборку и проверяет минимальную версию iOS в IPA. Временный каталог удаляется при завершении, в том числе при ошибке. Имеющийся IPA не перезаписывается. Для установки нужна подпись. Успешная упаковка не гарантирует запуска игры.
