import Foundation

/// Apply only when presenting diagnostics. Parsers, counters and log files need the original bytes.
enum ForgeRussian {
    static let phrases: [(String, String)] = [
        ("assembling the framework (host + modules, no linker)", "Сборка среды выполнения и модулей"),
        ("signing the framework in-process (zsign, no codesign)", "Подпись среды выполнения через zsign"),
        ("reading the game's shaders through its Oodle decoder", "чтение шейдеров игры через декодер Oodle"),
        ("reading the game's shaders", "чтение шейдеров игры"),
        ("translating for this iPhone", "подготовка для этого iPhone"),
        ("the library for ", "библиотека для "), (" is already here", " уже загружена"),
        ("rewriting the modules", "Преобразование модулей"),
        ("shader post-rewrites", "Обработка шейдеров"),
        ("translating the shaders", "Преобразование шейдеров"),
        ("compiling shaders", "Компиляция шейдеров"),
        ("extracting the game", "Извлечение игры"), ("extracting files", "Извлечение файлов"),
        ("shaders:", "Шейдеры:"), (" shaders)", " шейдеров)"),
        ("No space left on device", "На устройстве нет свободного места"),
        ("No such file or directory", "Файл или папка не найдены"),
        ("Permission denied", "Доступ запрещён"), ("Operation not permitted", "Операция запрещена"),
        ("out of memory", "Недостаточно оперативной памяти"),
        ("not enough space", "Недостаточно места"), ("invalid format", "Неверный формат"),
        ("FAILED:", "Ошибка:"), ("ERROR:", "Ошибка:"), ("WARNING:", "Предупреждение:"),
        ("chain: start", "Начало сборки"), ("chain: done", "Сборка завершена"),
        ("profile source:", "Источник профиля:"), ("entrée : ", "Исходный файл — "),
        ("type inconnu", "неизвестный тип"), ("moteur : ", "Движок — "),
        ("écarté : ", "Отклонено — "), ("à câbler (aucun commutateur moteur) : ", "Нет параметра движка — "),
        ("drapeau laissé au réglage du joueur : ", "Выбрано игроком — "),
        ("archive GPU : pré-compilation complète demandée pour ce lancement", "Архив графики — полная компиляция перед запуском")
    ]

    static func display(_ text: String) -> String {
        var result = text
            .replacingOccurrences(of: "seedds/nxnative", with: "сетевой профиль")
            .replacingOccurrences(of: "ibuilder_create", with: "инициализация")
            .replacingOccurrences(of: "ibuilder_run_chain", with: "сборка")
            .replacingOccurrences(of: #"(?i)\biBuilder(?:NX)?\b"#, with: "NXForgeGG", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)\b(?:nxnative|nx2apple|hc-nv2msl)\b"#, with: "движок", options: .regularExpression)
        for (source, translation) in phrases where result.contains(source) {
            result = result.replacingOccurrences(of: source, with: translation)
        }
        return result
    }
}
