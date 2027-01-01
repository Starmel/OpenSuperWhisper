# Навигация в настройках: материалы и решения

Подборка материалов, по которым переделан экран настроек, и то, что из них применено.

## Apple

- [Settings (HIG)](https://developer.apple.com/design/human-interface-guidelines/settings): разделы всегда видны, текущий выделен, его название стоит в заголовке, при открытии восстанавливается последний раздел, настроек как можно меньше.
- [Sidebars (HIG)](https://developer.apple.com/design/human-interface-guidelines/sidebars): знакомые символы SF Symbols, не больше двух уровней, ничего важного внизу панели.
- [Layout (HIG)](https://developer.apple.com/design/human-interface-guidelines/layout): связанное группируется, редкое раскрывается на вложенных экранах.
- [Segmented controls (HIG)](https://developer.apple.com/design/human-interface-guidelines/segmented-controls): выбор из близких вариантов; для переключения экранов в основной области окна не подходит.
- [Toggles (HIG)](https://developer.apple.com/design/human-interface-guidelines/toggles): переключатель в строке списка; для двух–пяти взаимоисключающих вариантов нужны радиокнопки, состояние не передаётся одним цветом.
- [Pop-up buttons (HIG)](https://developer.apple.com/design/human-interface-guidelines/pop-up-buttons): меню для плоского списка, когда не нужно видеть все варианты сразу.
- [What's new in AppKit, WWDC22](https://developer.apple.com/videos/play/wwdc2022/10074/): сгруппированная форма в стиле System Settings для экранов с большим числом элементов.

## Статьи и другие платформы

- [Progressive Disclosure, NN/g](https://www.nngroup.com/articles/progressive-disclosure/): частое на первом экране, редкое на втором, переход к нему очевиден.
- [Tabs, Used Right, NN/g](https://www.nngroup.com/articles/tabs-used-right/): вкладки нужны, когда содержимое чётко делится на группы.
- [Android settings design guidelines](https://source.android.com/docs/core/settings/settings-guidelines): текущее значение видно сразу, частое сверху, длинное на отдельном экране.
- [Guidelines for app settings, Microsoft](https://learn.microsoft.com/en-us/windows/apps/design/app-settings/guidelines-for-app-settings): группы с заголовками, радиокнопки до пяти вариантов, изменения применяются сразу.

## Что применено

| Было | Стало | Почему |
| --- | --- | --- |
| Список языков tinyASR внутри Model, Memory под ним | Список на отдельной странице Language Packs, Memory видно без прокрутки | Progressive disclosure |
| Три переключателя подряд: движок, режим, Languages / Packs | Карточки движков и один переключатель режима | Разные по смыслу элементы выглядят по-разному |
| Languages и Packs показывают одно и то же | Один список: Installed и Available | Меньше уровней навигации |
| Тип триггера выбирается текстом | Карточки со значками и рисунок клавиатуры или мыши с подсветкой | Выбор виден сразу |
| Настройки открывались на первом разделе | Открывается последний раздел | HIG, Settings |
| Настройки, которые Parakeet не использует, и пустой Debug mode | Показано только то, что читает выбранный движок | Настройка обязана работать |
| Движок без модели выбран, но диктует прежний, без пояснений | Под карточками написано, что скачать и что работает сейчас | Состояние видно сразу |
| Автоудаление: переключатель и отдельный срок | Одно меню от Never до 90 дней | Нет зависимых настроек |
| Самодельные блоки | `Form` со стилем `.grouped` | Вид и поведение как в System Settings |
| Язык и режим tinyASR в Model, язык ещё раз в Transcription | Model у всех движков одинаковый: модели, память, папка. Язык и режим только в Transcription | Одна настройка в одном месте |
