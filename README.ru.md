<p align="center"><img src=".github/assets/logo.png" width="140" alt="Highball — высокий стакан со льдом"></p>
<h1 align="center">Highball</h1>
<p align="center"><b>Запускайте игры для Windows на Mac с чипом Apple. Бесплатно, с открытым исходным кодом и возможностью выбирать сборку Wine.</b></p>

<p align="center"><a href="README.md">English</a> · <a href="README.zh-CN.md">简体中文</a> · Русский</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-blue" alt="Лицензия GPL-3.0"></a>
  <a href="https://github.com/gauthierpiarrette/highball/releases/latest"><img src="https://img.shields.io/github/v/release/gauthierpiarrette/highball" alt="Последний выпуск"></a>
  <a href="https://github.com/gauthierpiarrette/highball/actions/workflows/ci.yml"><img src="https://github.com/gauthierpiarrette/highball/actions/workflows/ci.yml/badge.svg" alt="Автоматические проверки"></a>
  <a href="https://github.com/gauthierpiarrette/highball/stargazers"><img src="https://img.shields.io/github/stars/gauthierpiarrette/highball?logo=github&label=stars" alt="Звёзды на GitHub"></a>
  <img src="https://img.shields.io/badge/Apple%20Silicon-macOS%2014%2B-lightgrey" alt="Чип Apple, macOS 14 или новее">
  <a href="https://discord.gg/WnyYpXuf67"><img src="https://img.shields.io/badge/Discord-join-5865F2?logo=discord&logoColor=white" alt="Присоединиться к серверу Highball в Discord"></a>
</p>

<p align="center"><img src=".github/assets/app.png" width="760" alt="Библиотека Highball с фильтром Steam. На каждой из двенадцати обложек указаны источник игры и оценка из открытой базы. Все игры проверены."></p>

Highball — нативное приложение для macOS с утилитой командной строки. Оно само настраивает Wine, DXMT, D3DMetal и DXVK,
устанавливает Steam или подключает вашу библиотеку Epic. Для каждой игры Highball подсказывает, что работает,
где могут возникнуть проблемы и какой рендерер выбрать.

В основе этих рекомендаций лежит открытая база совместимости под лицензией CC0. В ней собраны результаты
проверенных запусков, оценки разных рендереров для каждой игры и список игр, которые блокирует античит
уровня ядра. У каждой записи есть источник. Базу можно использовать в других проектах. Исходные данные
доступны в [highball-db](https://github.com/gauthierpiarrette/highball-db), а поиск по ним — на
[gethighball.com/database](https://gethighball.com/database/). Проверьте, запустится ли игра, ещё до её загрузки.

## Скачать

### [Скачать Highball для Mac с чипом Apple (.dmg)](https://github.com/gauthierpiarrette/highball/releases/latest/download/Highball.dmg)

Требуется macOS 14 или новее. Приложение прошло проверку Apple (нотаризацию). Перетащите Highball в папку
«Программы», откройте его и нажмите **Начать**. Highball при необходимости установит Rosetta, загрузит движок,
подготовит контейнер и предложит выбрать источник игр — Steam, Epic или имеющуюся у вас программу для Windows.

Установить Highball можно и через Homebrew.

```sh
brew install --cask highball
```

Перед запуском игры из Epic Highball проверяет обновления через Legendary. Если есть новая версия, выберите
**Обновить и играть**, **Играть без обновления** или **Отмена**. Во время обновления виден ход загрузки.
Обновление можно остановить, но для запуска игры его придётся завершить. Саму проверку можно пропустить.
Она длится не более 10 секунд. При запуске без сети Highball пропускает проверку и синхронизацию облачных
сохранений и использует автономный режим Legendary, если игра его поддерживает.

Сомневаетесь, запустится ли игра? **[Проверьте её в базе совместимости →](https://gethighball.com/database/)**

> **Бета-версия.** Настройка в одно нажатие, вход в Steam и запуск игры уже работают. Highball
> подбирает графический режим для каждой игры по данным из базы, ускоряет запуск с помощью msync и
> обновляется автоматически. Приложение бесплатно. Движки собираются из заранее выбранных версий
> компонентов с проверкой контрольных сумм SHA-256. Данные о совместимости можно свободно использовать
> в других проектах.

## Запустится ли моя игра?

В открытой базе CC0 можно найти результаты проверки рендереров, фактическую частоту кадров и источники
этих сведений. Проверенные запуски, отчёты сообщества и автоматические прогнозы помечены по-разному.
Если запуск невозможен из-за античита уровня ядра, вы узнаете об этом до того, как скачаете 80 ГБ.

### [Найти игру в базе →](https://gethighball.com/database/)

Например, Cyberpunk 2077 на M5 выдаёт 60–82 кадра/с при использовании D3DMetal и FSR 2.1.
Red Dead Redemption 2 работает на M1 Pro благодаря исправлению MoltenVK, которое уже предложили
разработчикам проекта. Можно переключать рендереры, запускать 32-разрядные приложения через WoW64
в Wine, устанавливать компоненты Windows и ReShade, подключать библиотеки Epic через Legendary и GOG через gogdl.

## Лаунчеры

Steam и Epic работают с движком по умолчанию. Для Epic используется клиент Legendary. Rockstar, EA app и Ubisoft Connect
открывают окно входа во встроенном браузере. Для него нужен движок Highball на базе Wine 11, собранный
из исходников CrossOver 26.3. Если он требуется игре, Highball предложит его при нажатии **Играть**.
В настройках можно перевести на этот движок и существующий контейнер.

Разработчики проверили вход в Rockstar и запуск GTA V и Red Dead Redemption 2, а также
вход в EA app и запуск The Sims 4. В Ubisoft Connect и Battle.net
открываются окна входа, но запуск игр через них пока не проверяли.

GOG Galaxy по-прежнему показывает чёрный экран, поэтому войти через него нельзя. Выберите
**Подключить GOG** и войдите в учётную запись на сайте GOG в браузере. Highball возьмёт на себя
функции Galaxy с помощью утилит gogdl и comet от Heroic. Игры из библиотеки GOG можно будет
устанавливать прямо в контейнер. В Highball будут доступны обложки, достижения и облачные
сохранения. Highball также распознаёт игры GOG, установленные с помощью автономных установщиков.

Известные проблемы каждого лаунчера перечислены в поле `knownIssues` соответствующего рецепта.

## Начало работы

Нужны Mac с чипом Apple и macOS 14 или новее. При необходимости Highball предложит установить Rosetta 2.

При первом запуске Highball загружает движок объёмом в несколько сотен мегабайт, а Steam
распаковывает собственный клиент размером около 235 МБ. С Rosetta это может занять от 15 до 25 минут.
Внизу окна видны текущий этап, прошедшее время и обычная продолжительность этапа. Дождитесь окончания
процесса. Если он остановится, перезапустите Highball, и настройка продолжится.

Чтобы удалить Highball, переместите Highball.app и папку `~/Library/Application Support/Highball/` в Корзину.
Если вы устанавливали утилиту командной строки в настройках, удалите также `~/.local/bin/highball`
и блок Highball в `~/.zprofile`, если он там есть.

В приложениях Windows работают сочетания ⌘C, ⌘V и ⌘A. Клавиша Command соответствует Ctrl, а Option —
Alt, чтобы в играх работали сочетания с Alt. В разделе **Настройки → Контейнеры** можно отключить эту
функцию для отдельного контейнера. Тогда Wine будет по умолчанию воспринимать Command как Alt.

<details><summary>Предпочитаете терминал? В командной строке доступны все возможности приложения.</summary>

В Highball откройте **Настройки → Устранение неполадок → Установить утилиту командной строки**.
Появится файл `~/.local/bin/highball`. Выберите **Добавить в PATH Терминала…**. Команда
`highball` станет доступна при следующем запуске zsh в режиме входа.

Утилиту можно собрать и отдельно из исходников. В команде `engine accept` замените
`<the id install printed>` на идентификатор, который выведет команда `engine install`.

```sh
git clone https://github.com/gauthierpiarrette/highball && cd highball        # приложение и утилита
git clone https://github.com/gauthierpiarrette/highball-db ../highball-db     # рецепты и база игр (CC0)
swift build -c release
.build/release/highball engine install spike/engine-manifest.json
.build/release/highball engine accept <the id install printed> apple-gptk-license-2023-08-17  # по желанию, для D3DMetal
.build/release/highball bottle create play --recipe steam
.build/release/highball run play Steam
```

Первая команда скачивает репозиторий `highball` и переходит в его корневую папку. Все остальные команды
выполняйте из неё. Пути к рецептам и базе отсчитываются от текущей папки. Папка `highball-db` должна
находиться рядом с `highball`.
</details>

Уже сыграли? Команда `highball report` позволяет отправить результат в открытую базу. В ней уже есть
отчёты сообщества для M4, M5 и macOS 15. Чтобы сообщить об ошибке самого Highball, нажмите
**Сообщить о проблеме…** в приложении. Вопросы можно задать в [Discord Highball](https://discord.gg/WnyYpXuf67).

## Почему Highball устроен именно так

В 2025 году проект [Whisky](https://github.com/Whisky-App/Whisky) отправили в архив.
Чтобы Highball не постигла та же участь, разработчики придерживаются нескольких принципов.

- **Свободный выбор движка и открытые исправления.** Для сборки движков используются конкретные версии
  компонентов с проверкой SHA-256. Там, где это возможно, берутся готовые выпуски проектов — сборки
  [Gcenx](https://github.com/Gcenx), [DXMT](https://github.com/3Shain/dxmt) и пакет компонентов
  [Sikarugir](https://github.com/Sikarugir-App/Sikarugir) для запуска приложений. Если игре требуется исправление, которого
  ещё нет в выпусках, оно и скрипт сборки хранятся в `spike/`. Так было с MoltenVK для Red Dead
  Redemption 2, Wine для Guardians of the Galaxy и сборкой Wine 11 из исходников CrossOver 26.3.
  Готовая сборка публикуется в выпусках GitHub с контрольной суммой, а исправление отправляется
  разработчикам исходного проекта (например, [MoltenVK №2825](https://github.com/KhronosGroup/MoltenVK/pull/2825)).
  Для обновления движка достаточно предложить изменение JSON через pull request.
- **В основе проекта лежит база данных.** Рецепты хранят параметры вроде `sync: none` для Steam или
  требования использовать DXVK для конкретной игры. Данные распространяются под CC0, история изменений
  доступна. Пользоваться ими могут все, в том числе пользователи CrossOver. Нам неизвестны другие
  машиночитаемые наборы рецептов для Wine на Mac под CC0.
- **Поддержка других проектов.** Об ошибках мы сообщаем разработчикам соответствующих проектов.
  Ссылки для пожертвований ведут к Gcenx и DXMT. Тем, кому нужна коммерческая поддержка, мы рекомендуем
  [CrossOver](https://www.codeweavers.com/crossover). Доходы от продаж CrossOver финансируют
  основную часть работ над Wine для Mac.

## Архитектура

Приложение и утилита `highball` используют общую библиотеку **HighballKit**. *Движок* — сборка Wine
для определённой архитектуры со своим идентификатором. Её компоненты хранятся в `engines/<id>`,
а их контрольные суммы указаны в манифесте. *Контейнер* — это `WINEPREFIX` и файл `bottle.json`.
Рендереры (WineD3D, DXMT, D3DMetal и DXVK) подключаются при запуске через каталоги, указанные в
`WINEDLLPATH_PREPEND`. *Рецепты* описывают в JSON последовательность действий с контейнером
(`installer`, `registry`, `winetricks`, `sync`, `renderer`, `pin`, `copy`, `file`, `note`).
Для использования D3DMetal нужно явно принять лицензию Apple Game Porting Toolkit.
Сам D3DMetal через этот репозиторий не распространяется.

Движок обязательно включает ядро Wine. Вспомогательные библиотеки и рендереры могут входить в один пакет
или поставляться отдельно. При установке и приложение, и утилита проверяют одни и те же
[требования к движку](docs/engine-manifest.md), контрольные суммы компонентов и наличие основных файлов
Wine до завершения установки. Формат описан в [схеме JSON v0](schemas/engine-manifest-v0.schema.json).
Поля `layout` и `verified` служат для справки.

## Участие в проекте

- **Результаты запуска игр.** Команда `highball report <bottle> "<title>" --rating N` открывает
  заполненную форму отчёта о совместимости в [highball-db](https://github.com/gauthierpiarrette/highball-db).
  После одобрения отчёты автоматически попадают в `db/reports/`.
- **Ошибки Highball.** Выберите **Highball → Сообщить о проблеме…**. В форму уже будут добавлены
  сведения о системе и журнал.
- **Рецепты.** Предлагайте изменения в каталоге `recipes/` проекта
  [highball-db](https://github.com/gauthierpiarrette/highball-db) через pull request и прикладывайте
  вывод утилиты. У проверенного рецепта есть поле `lastVerified` с идентификатором движка, версией macOS и
  моделью чипа. По нему можно понять, насколько актуальны результаты.
- **Движки.** В pull request обновите версии в манифесте и укажите, как проверили изменения.

## Лицензии

Приложение, утилита и HighballKit распространяются под **GPL-3.0** ([LICENSE](LICENSE)).
Рецепты и база данных — под **CC0-1.0** (см. [highball-db](https://github.com/gauthierpiarrette/highball-db)).
Wine использует LGPL, DXMT — MIT/LGPL, DXVK — Zlib. На D3DMetal распространяется лицензия Apple
для некоммерческого использования. Он загружается отдельно и не изменяется. У Highball нет и не будет
платного тарифа. Лицензии GPL-3.0 на приложение и CC0 на данные позволяют всем бесплатно пересобирать
и распространять проект.

## Благодарности

В основе Highball лежит [Wine](https://winehq.org). Отдельное спасибо [Gcenx](https://github.com/Gcenx)
за бесплатные сборки Wine для Mac и всё необходимое для их выпуска, а также
[CodeWeavers](https://www.codeweavers.com) за исходники CrossOver, на которых основан движок Wine 11.

Highball также использует [DXMT от 3Shain](https://github.com/3Shain/dxmt),
[Sikarugir](https://github.com/Sikarugir-App/Sikarugir) и Apple Game Porting Toolkit.
На устройство Highball повлиял и пример [Whisky](https://github.com/Whisky-App/Whisky), авторы которого
открыто рассказывали об ограничениях проекта.
