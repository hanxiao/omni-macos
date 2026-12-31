# Omni in eight languages: how it is written

For whoever translates a new string (a person or an agent). The catalog is `App/Localizable.xcstrings`; the site's
words are in `Tools/site/i18n/`. Both follow this page, so the app and the site say the same thing the same way.

## The voice

Omni's English is plain and short: it names the thing and stops. A translation is written the way a careful Mac
developer who grew up in that language would write their own app, not the way the English would read if its words
were swapped one by one.

- Translate what the string does, not its words. If the natural phrase in the language is shorter, longer or built
  the other way round, write that. "Search as you type" is not "search like you type".
- A label is a label: a noun phrase or an imperative, as macOS writes its own in that language. A sentence that
  explains is a sentence, with its full stop.
- Warm, never chatty. No exclamation marks the English does not have, no "please" the English does not have, no
  marketing words. Where a language needs a softener to be polite (Japanese, Korean), use the ordinary one.
- What macOS already has a word for takes macOS's word, exactly (the table below). Someone who has used a Mac in
  that language for years must not meet a second word for Finder's "Show in Finder".
- Keep it as short as the language allows: a row in Settings is one line, a button a few words. When the natural
  translation is much longer than the English, look for the shorter natural one before accepting it.
- Never translate: Omni, Mac, Finder, iCloud, Photos' album names, QuickTime Player, Claude, MCP, OCR, GPU, ANE, a
  model's name (v5.1-omni-nano, jina-ocr-v1), `.omniignore`, file names, paths, code, a search qualifier (`kind:`,
  `in:`, `after:`), a key (⌘D).
- Placeholders (`%@`, `%lld`, `%1$@`) stay, and may move: use `%1$@`, `%2$lld` when the order changes.
- Units: px, GB, MB, ms stay; a number and its unit follow the language's spacing.

## Each language

| | Address | Notes |
|---|---|---|
| zh-Hans | 你 | Mainland usage and Apple's terms (文件, 文件夹, 设置, 访达). Full-width punctuation；a space between Chinese and Latin letters or digits ("Omni 需要…", "30 天"). Short: drop 的 and 您 where they add nothing. |
| zh-Hant | 你 | Taiwan usage and Apple's terms (檔案, 檔案夾, 設定, Finder, 截圖, 影片, 網路). Not a character conversion of zh-Hans: 視訊 is 影片, 文件 is 檔案, 默认 is 預設, 信息 is 資訊. Full-width punctuation, a space between Chinese and Latin. |
| ja | です・ます | Labels end in a noun (体言止め); sentences are polite, not humble. Apple's katakana without the long mark where Apple drops it (フォルダ, サーバ, ブラウザ, メモリ). Full-width punctuation, no space between Japanese and Latin except where Apple has one ("Finder に表示" is "Finderに表示"). |
| ko | 합니다 / 하세요 | Labels are noun phrases; explanations end -합니다, requests -하세요. Apple's terms (폴더, 설정, 휴지통, 스크린샷, 클립보드, 색인). Spaces as Korean writes them. |
| de | du | As macOS has since 2021. Apple's terms (Ordner, Einstellungen, Zwischenablage, Bildschirmfoto, Papierkorb). A NO-BREAK space (U+00A0) before every ellipsis, as macOS writes it ("Öffnen …", "Sichern …": an ordinary space lets the line break there). „Anführungszeichen“. Compounds over chains of genitives; no Denglisch where a German word is usual, but Index, Modell and Tags stay. |
| fr | vous | Apple's terms (Réglages, dossier, presse-papiers, capture d’écran, Corbeille). Typographic apostrophe ’, « guillemets » with narrow no-break spaces, a no-break space before : ; ! ? Infinitive for buttons and menu items ("Afficher dans le Finder"). |
| es | tú | Neutral, international Spanish as Apple writes it (Ajustes, carpeta, portapapeles, captura de pantalla, Papelera). ¿ ¡ where a question or exclamation is. Infinitive for buttons and menu items ("Mostrar en el Finder"). |

## The words

macOS's own words are measured, not remembered: `Tools/i18n/systerms.py build` reads this Mac's string tables (Finder, AppKit,
System Settings, Photos, Preview, the privacy pane: 5,800 English strings with what the system says for each in the seven
languages), and `systerms.py check` lists every key of Omni whose English is one of them and whose translation is not the
system's. Most differ for a reason (Omni's "Type" is typing, the system's a kind; "Link" a verb, the system's a noun); the ones
that mean the same thing take the system's word. Names change between systems: the pane is 隐私与安全 on macOS 26 and 27 and was
隐私与安全性 before.

What macOS names, by its name in macOS:

| English | zh-Hans | zh-Hant | ja | ko | de | fr | es |
|---|---|---|---|---|---|---|---|
| Settings | 设置 | 設定 | 設定 | 설정 | Einstellungen | Réglages | Ajustes |
| General | 通用 | 一般 | 一般 | 일반 | Allgemein | Général | General |
| Show in Finder | 在访达中显示 | 顯示於Finder | Finderに表示 | Finder에서 보기 | Im Finder zeigen | Afficher dans le Finder | Mostrar en el Finder |
| Quick Look | 快速查看 | 快速查看 | クイックルック | 훑어보기 | Übersicht | Coup d’œil | Vista rápida |
| Open With | 打开方式 | 打開檔案的應用程式 | このアプリケーションで開く | 다음으로 열기 | Öffnen mit | Ouvrir avec | Abrir con |
| Copy | 拷贝 | 拷貝 | コピー | 복사하기 | Kopieren | Copier | Copiar |
| Move to Trash | 移到废纸篓 | 丟到垃圾桶 | ゴミ箱に入れる | 휴지통으로 이동 | In den Papierkorb legen | Placer dans la corbeille | Trasladar a la papelera |
| Folder | 文件夹 | 檔案夾 | フォルダ | 폴더 | Ordner | dossier | carpeta |
| File | 文件 | 檔案 | ファイル | 파일 | Datei | fichier | archivo |
| Desktop | 桌面 | 桌面 | デスクトップ | 데스크탑 | Schreibtisch | Bureau | Escritorio |
| Documents | 文稿 | 文件 | 書類 | 문서 | Dokumente | Documents | Documentos |
| Downloads | 下载 | 下載項目 | ダウンロード | 다운로드 | Downloads | Téléchargements | Descargas |
| Photos (the app) | 照片 | 照片 | 写真 | 사진 | Fotos | Photos | Fotos |
| Clipboard | 剪贴板 | 剪貼板 | クリップボード | 클립보드 | Zwischenablage | presse-papiers | portapapeles |
| Screenshot | 截屏 | 截圖 | スクリーンショット | 스크린샷 | Bildschirmfoto | capture d’écran | captura de pantalla |
| Screen recording (permission) | 录屏 | 螢幕錄製 | 画面収録 | 화면 기록 | Bildschirmaufnahme | enregistrement de l’écran | grabación de pantalla |
| Screen & System Audio Recording (the Privacy list) | 录屏与系统录音 | 螢幕與系統錄音 | 画面収録とシステムオーディオ録音 | 화면 및 시스템 오디오 녹음 | Aufnahme von Bildschirm & Systemaudio | Enregistrement de l’écran et des sons du système | Grabación de pantalla y del audio del sistema |
| Privacy & Security | 隐私与安全 | 隱私權與安全性 | プライバシーとセキュリティ | 개인정보 보호 및 보안 | Datenschutz & Sicherheit | Confidentialité et sécurité | Privacidad y seguridad |
| Local Network | 本地网络 | 區域網路 | ローカルネットワーク | 로컬 네트워크 | Lokales Netzwerk | Réseau local | Red local |
| Check for Updates… | 检查更新… | 檢查更新項目⋯ | アップデートを確認… | 업데이트 확인… | Nach Updates suchen … | Rechercher les mises à jour… | Buscar actualizaciones… |
| About Omni | 关于 Omni | 關於 Omni | Omniについて | Omni에 관하여 | Über Omni | À propos d’Omni | Acerca de Omni |
| Tags (Finder's) | 标签 | 標籤 | タグ | 태그 | Tags | tags | etiquetas |
| Image (a kind of file) | 图像 | 影像 | 画像 | 이미지 | Bild | image | imagen |
| Video | 视频 | 影片 | ビデオ | 비디오 | Video | vidéo | vídeo |
| Import | 导入 | 輸入 | 読み込む | 가져오기 | Importieren | Importer | Importar |
| Remove | 移除 | 移除 | 削除 | 제거 | Entfernen | Supprimer | Eliminar |
| Enclosing Folder | 上层文件夹 | 上層檔案夾 | 上位フォルダ | 상위 폴더 | Übergeordneter Ordner | Dossier parent | Carpeta contenedora |
| Markdown | Markdown | Markdown | マークダウン | Markdown | Markdown | Markdown | Markdown |
| Off (a setting's value) | 已关闭 | 關閉 | オフ | 끔 | Aus | Désactivé | Desactivado |
| Neural Engine | 神经网络引擎 | 神經網路引擎 | Neural Engine | Neural Engine | Neural Engine | Neural Engine | Neural Engine |
| Shortcuts (the app) | 快捷指令 | 捷徑 | ショートカット | 단축어 | Kurzbefehle | Raccourcis | Atajos |
| Services (menu) | 服务 | 服務 | サービス | 서비스 | Dienste | Services | Servicios |
| System Default (language) | 系统默认 | 系統預設值 | システムデフォルト | 시스템 기본값 | Systemstandard | Langue du système | Idioma del sistema |

Omni's own words. One word per idea, in every string:

| English | Means | zh-Hans | zh-Hant | ja | ko | de | fr | es |
|---|---|---|---|---|---|---|---|---|
| index (noun) | what Omni has read of the files | 索引 | 索引 | インデックス | 색인 | Index | index | índice |
| index (verb), indexing | reading files into it | 建立索引 | 製作索引 | インデックスを作成 | 색인 생성 | indexieren, Indexierung | indexer, indexation | indexar, indexación |
| search by meaning | finding by what a file is about | 按含义搜索 | 依語意搜尋 | 意味で検索 | 의미로 검색 | nach Bedeutung suchen | rechercher par le sens | buscar por significado |
| passage | the part of a file a search matched | 段落 | 段落 | 該当箇所 | 구절 | Textstelle | passage | pasaje |
| chunk | a piece a long text is cut into | 文本块 | 文字區塊 | チャンク | 청크 | Abschnitt | segment | fragmento |
| scan | a page that is a picture of text | 扫描件 | 掃描文件 | スキャン | 스캔 | Scan | document numérisé | documento escaneado |
| transcript, transcribe | the text OCR reads off a scan | 转写文本，转写 | 轉寫文字，轉寫 | 文字起こし | 텍스트 변환 | Transkript, transkribieren | transcription, transcrire | transcripción, transcribir |
| embedding model | the model that reads files for search | 嵌入模型 | 嵌入模型 | 埋め込みモデル | 임베딩 모델 | Embedding-Modell | modèle d’embedding | modelo de embeddings |
| decision model | answers yes or no about a text | 判断模型 | 判斷模型 | 判定モデル | 판단 모델 | Entscheidungsmodell | modèle de décision | modelo de decisión |
| tags (Omni's, on pictures) | words Omni gives a picture | 标签 | 標籤 | タグ | 태그 | Tags | tags | etiquetas |
| Linked Macs | other Macs searched from this one | 已关联的 Mac | 已連結的 Mac | リンクしたMac | 연결된 Mac | Verknüpfte Macs | Mac liés | Mac enlazados |
| link (verb) | pair two Macs | 关联 | 連結 | リンク | 연결 | verknüpfen | lier | enlazar |
| relay | a Mac that carries two others' connection | 中继 | 中繼 | 中継 | 중계 | Relais | relais | repetidor |
| Serving (the pane) | Omni answering agents and programs | 服务 | 服務 | サービス | 서비스 | Dienste | Service | Servicio |
| server | the local server in that pane | 服务器 | 伺服器 | サーバ | 서버 | Server | serveur | servidor |
| agent | an AI program that uses Omni | 智能体 | AI 代理 | エージェント | 에이전트 | Agent | agent | agente |
| Capture (the pane) | clipboard and screenshots, recorded | 记录 | 記錄 | キャプチャ | 캡처 | Aufzeichnung | Capture | Captura |
| clipboard history | what was copied, kept | 剪贴板历史 | 剪貼板歷史 | クリップボード履歴 | 클립보드 기록 | Zwischenablage-Verlauf | historique du presse-papiers | historial del portapapeles |
| History | past searches | 历史记录 | 歷史記錄 | 履歴 | 기록 | Verlauf | Historique | Historial |
| Recents | files indexed lately | 最近使用 | 最近項目 | 最近の項目 | 최근 사용 | Zuletzt benutzt | Récents | Recientes |
| bookmark (a search) | a search kept in the sidebar | 书签 | 書籤 | ブックマーク | 북마크 | Lesezeichen | signet | marcador |
| ignore rules | patterns that leave files out | 忽略规则 | 忽略規則 | 除外ルール | 제외 규칙 | Ignorierregeln | règles d’exclusion | reglas de exclusión |
| folder map | a folder's files drawn as a map | 文件夹地图 | 檔案夾地圖 | フォルダマップ | 폴더 지도 | Ordnerkarte | carte du dossier | mapa de la carpeta |
| benchmark | the speed test in developer mode | 基准测试 | 效能測試 | ベンチマーク | 벤치마크 | Benchmark | test de performance | prueba de rendimiento |
| near-identical | almost the same file | 近似重复 | 近似重複 | ほぼ同一 | 거의 동일 | fast identisch | quasi identique | casi idéntico |
| headroom (memory) | memory Omni may use on top | 余量 | 餘裕 | 余裕 | 여유 메모리 | Reserve | marge | margen |

Settled by the second readers against the system's tables (2026-12-30), and now the rule: Japanese writes 画像 for an
image everywhere (macOS 27's tables say 画像 145 times and イメージ never, outside ディスクイメージ, which stays); Traditional
Chinese writes Finder with no space before it where macOS does ("顯示於Finder"), 輸入 for Import, and 這台 Mac for this Mac in
every sentence (macOS has 這部Mac and 這台Mac both); Korean takes macOS's 북마크
and 최근 사용; Spanish says Eliminar for both Remove and Delete, as macOS does; German has one verb, aktualisieren, for Update
and Upgrade, French two (mettre à jour, mettre à niveau). A sentence that names a switch or a menu item names it in the
catalog's own words: "Images and Videos will be turned on" quotes the two switches in Settings > Files. The site's
one-minute films are ビデオ in Japanese, as Apple's Japanese pages write "Watch the film" (ビデオを見る), never 映画 or フィルム.

In Chinese the Neural Engine is written 神经网络引擎 (ANE) / 神經網路引擎 (ANE) the first time in a pane and ANE after
it, as the English writes "Neural Engine (ANE)" and then "ANE".
