// Fanctl menu bar app — localized (en/zh/ja/ko/es/fr/de/ru)
// Low-overhead by design: 15s refresh closed / 2s open; UI reads daemon status
// files only and never touches SMC directly.
import AppKit

// 开发/自测开关（均为可选环境变量）：
//   FANCTL_RUNDIR=<dir>    覆盖运行目录（默认 /usr/local/var/fanctl）
//   FANCTL_SNAPSHOT=<dir>  快照模式：把面板/菜单渲染成 PNG（浅色+深色）后退出，不碰状态栏、不发命令
//   FANCTL_LANG=<code>     覆盖界面语言（不写入用户 defaults）
let env = ProcessInfo.processInfo.environment
func envValue(_ k: String) -> String? { env[k].flatMap { $0.isEmpty ? nil : $0 } }
let runDir      = envValue("FANCTL_RUNDIR") ?? "/usr/local/var/fanctl"
let statusPath  = runDir + "/status.json"
let historyPath = runDir + "/history.jsonl"
let cmdDir      = runDir + "/cmd"
let cmdPath     = cmdDir + "/cmd"
let snapshotDir = envValue("FANCTL_SNAPSHOT")
let keepRunningKey = "keepRunningAfterQuit"
let uninstallTool = "/usr/local/libexec/fanctl/uninstall.sh"
let daemonPlist = "/Library/LaunchDaemons/io.fanctl.daemon.plist"
let feedbackEmail = "tomeageer@gmail.com"
let websiteURL    = "https://tomeageer.com"
let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
var fanMin = 2000.0            // 由守护进程按机型探测后回填
var fanMax = 7826.0
var rpmAxisMax = 8000.0
var ffGain = 110.0             // 由守护进程回填：每瓦发热需要多少转速（回退用）
// 本机热模型（守护进程在线辨识）：散热功率 = (k0 + k1·rpm/1000) × (温度 − 环境温度)
struct ThermalModel { var k0: Double; var k1: Double; var tamb: Double; var n: Int }
var thermal: ThermalModel? = nil
var lowRangeOn = false          // 由守护进程状态回填
var spinFloor = 1000.0
var targetTemp: Double? = nil   // 当前性格的目标温度（status.target）
func dissipation(rpm: Double, temp: Double) -> Double? {
    guard let m = thermal else { return nil }
    return max(0, (m.k0 + m.k1 * rpm / 1000) * (temp - m.tamb))
}

// MARK: - 本地化

// 温度单位：默认跟随系统偏好（AppleTemperatureUnit，即"系统设置 → 语言与地区 → 温度"），
// 未显式设置时按地区推断；用户也可在面板里手动指定。
let tempUnitKey = "tempUnit"          // auto | c | f

func useFahrenheit() -> Bool {
    switch UserDefaults.standard.string(forKey: tempUnitKey) ?? "auto" {
    case "f": return true
    case "c": return false
    default:
        if let u = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleTemperatureUnit"] as? String {
            return u == "Fahrenheit"
        }
        if #available(macOS 13.0, *) {
            return Locale.current.measurementSystem == .us
        }
        return false
    }
}

/// 摄氏值 → 显示单位数值
func tDisp(_ c: Double) -> Double { useFahrenheit() ? c * 9 / 5 + 32 : c }
func tUnit() -> String { useFahrenheit() ? "°F" : "°C" }
func tFmt(_ c: Double, _ decimals: Int = 1) -> String {
    String(format: "%.\(decimals)f %@", tDisp(c), tUnit())
}

let langOverrideKey = "uiLangOverride"
let uiLang: String = {
    if let forced = envValue("FANCTL_LANG") { return forced }
    if let pick = UserDefaults.standard.string(forKey: langOverrideKey) { return pick }
    let p = Locale.preferredLanguages.first ?? "en"
    for c in ["zh", "ja", "ko", "es", "fr", "de", "ru"] where p.hasPrefix(c) { return c }
    return "en"
}()
// (语言代码, 母语名) — nil 代表跟随系统
let langChoices: [(String?, String)] = [
    (nil, ""), ("en", "English"), ("zh", "简体中文"), ("ja", "日本語"), ("ko", "한국어"),
    ("es", "Español"), ("fr", "Français"), ("de", "Deutsch"), ("ru", "Русский"),
]

func T(_ key: String) -> String {
    L10N[key]?[uiLang] ?? L10N[key]?["en"] ?? key
}

let L10N: [String: [String: String]] = [
    "smart":        ["en": "Smart Control", "zh": "智能调速", "ja": "スマート制御", "ko": "스마트 제어",
                     "es": "Control inteligente", "fr": "Régulation intelligente", "de": "Intelligente Regelung", "ru": "Умное управление"],
    "smartStandby": ["en": "Smart · Standby", "zh": "智能调速 · 待命", "ja": "スマート · 待機", "ko": "스마트 · 대기",
                     "es": "Inteligente · En espera", "fr": "Intelligente · Veille", "de": "Intelligent · Bereitschaft", "ru": "Умное · Ожидание"],
    "manual":       ["en": "Manual", "zh": "手动定速", "ja": "手動固定", "ko": "수동 고정",
                     "es": "Manual", "fr": "Manuel", "de": "Manuell", "ru": "Ручной"],
    "systemSched":  ["en": "System Scheduling", "zh": "系统调度", "ja": "システム制御", "ko": "시스템 제어",
                     "es": "Gestión del sistema", "fr": "Gestion système", "de": "Systemsteuerung", "ru": "Системное управление"],
    "batteryMode":  ["en": "On Battery · System", "zh": "电池供电 · 系统调度", "ja": "バッテリー · システム", "ko": "배터리 · 시스템",
                     "es": "Batería · Sistema", "fr": "Batterie · Système", "de": "Akku · System", "ru": "Батарея · Система"],
    "cpuTemp":      ["en": "CPU Temp", "zh": "CPU 温度", "ja": "CPU温度", "ko": "CPU 온도",
                     "es": "Temp. CPU", "fr": "Temp. CPU", "de": "CPU-Temp.", "ru": "Темп. CPU"],
    "sysPower":     ["en": "Power", "zh": "整机功耗", "ja": "消費電力", "ko": "시스템 전력",
                     "es": "Consumo", "fr": "Consommation", "de": "Leistung", "ru": "Мощность"],
    "runMode":      ["en": "Mode", "zh": "运行模式", "ja": "モード", "ko": "모드",
                     "es": "Modo", "fr": "Mode", "de": "Modus", "ru": "Режим"],
    "chartTitle":   ["en": "Temp / RPM History", "zh": "温度 / 转速历史", "ja": "温度 / 回転数の履歴", "ko": "온도 / 회전수 기록",
                     "es": "Historial temp/RPM", "fr": "Historique temp/RPM", "de": "Temp./Drehzahl", "ru": "Темп. и обороты"],
    "rpm":          ["en": "RPM", "zh": "转速", "ja": "回転数", "ko": "회전수",
                     "es": "RPM", "fr": "RPM", "de": "Drehzahl", "ru": "Обороты"],
    "win10":        ["en": "10 min", "zh": "10 分", "ja": "10分", "ko": "10분", "es": "10 min", "fr": "10 min", "de": "10 Min", "ru": "10 мин"],
    "win30":        ["en": "30 min", "zh": "30 分", "ja": "30分", "ko": "30분", "es": "30 min", "fr": "30 min", "de": "30 Min", "ru": "30 мин"],
    "win1h":        ["en": "1 h", "zh": "1 时", "ja": "1時間", "ko": "1시간", "es": "1 h", "fr": "1 h", "de": "1 Std", "ru": "1 ч"],
    "win2h":        ["en": "2 h", "zh": "2 时", "ja": "2時間", "ko": "2시간", "es": "2 h", "fr": "2 h", "de": "2 Std", "ru": "2 ч"],
    "now":          ["en": "now", "zh": "现在", "ja": "現在", "ko": "현재", "es": "ahora", "fr": "maintenant", "de": "jetzt", "ru": "сейчас"],
    "collecting":   ["en": "Collecting data…", "zh": "正在采集数据…", "ja": "データ収集中…", "ko": "데이터 수집 중…",
                     "es": "Recopilando datos…", "fr": "Collecte des données…", "de": "Daten werden gesammelt…", "ru": "Сбор данных…"],
    "fanSpeed":     ["en": "Fan Speed", "zh": "风扇转速", "ja": "ファン回転数", "ko": "팬 속도",
                     "es": "Velocidad del ventilador", "fr": "Vitesse du ventilateur", "de": "Lüftergeschwindigkeit", "ru": "Скорость вентилятора"],
    "releaseApply": ["en": "release to apply", "zh": "松开生效", "ja": "離すと適用", "ko": "놓으면 적용",
                     "es": "suelte para aplicar", "fr": "relâcher pour appliquer", "de": "loslassen zum Anwenden", "ru": "отпустите для применения"],
    "maxSpeed":     ["en": "Max Speed", "zh": "最大转速", "ja": "最大回転", "ko": "최대 속도",
                     "es": "Velocidad máxima", "fr": "Vitesse max", "de": "Maximale Drehzahl", "ru": "Макс. обороты"],
    "restoreSys":   ["en": "Restore System Control", "zh": "恢复系统调度", "ja": "システム制御に戻す", "ko": "시스템 제어로 복원",
                     "es": "Restaurar control del sistema", "fr": "Rendre au système", "de": "System übernehmen lassen", "ru": "Вернуть системе"],
    "panel":        ["en": "Control Panel…", "zh": "控制面板…", "ja": "コントロールパネル…", "ko": "제어판…",
                     "es": "Panel de control…", "fr": "Panneau de contrôle…", "de": "Kontrollpanel…", "ru": "Панель управления…"],
    "installSvc":   ["en": "Install / Update Service…", "zh": "安装 / 更新后台服务…", "ja": "サービスをインストール / 更新…", "ko": "서비스 설치 / 업데이트…",
                     "es": "Instalar / actualizar servicio…", "fr": "Installer / mettre à jour le service…", "de": "Dienst installieren / aktualisieren…", "ru": "Установить / обновить службу…"],
    "feedback":     ["en": "Send Feedback", "zh": "发送反馈", "ja": "フィードバックを送る", "ko": "피드백 보내기",
                     "es": "Enviar comentarios", "fr": "Envoyer un retour", "de": "Feedback senden", "ru": "Отправить отзыв"],
    "quit":         ["en": "Quit Fanctl", "zh": "退出 Fanctl", "ja": "Fanctl を終了", "ko": "Fanctl 종료",
                     "es": "Salir de Fanctl", "fr": "Quitter Fanctl", "de": "Fanctl beenden", "ru": "Выйти из Fanctl"],
    "svcDown":      ["en": "Service not running", "zh": "后台服务未运行", "ja": "サービスが動作していません", "ko": "서비스가 실행되지 않음",
                     "es": "Servicio no activo", "fr": "Service inactif", "de": "Dienst läuft nicht", "ru": "Служба не запущена"],
    "stale":        ["en": " (stale)", "zh": "（数据过期）", "ja": "（データ期限切れ）", "ko": " (오래된 데이터)",
                     "es": " (obsoleto)", "fr": " (périmé)", "de": " (veraltet)", "ru": " (устарело)"],
    "profile":      ["en": "Fan Profile", "zh": "调速性格", "ja": "制御プロファイル", "ko": "제어 프로파일",
                     "es": "Perfil", "fr": "Profil", "de": "Profil", "ru": "Профиль"],
    "pQuiet":       ["en": "Quiet", "zh": "安静", "ja": "静音", "ko": "조용함",
                     "es": "Silencioso", "fr": "Silencieux", "de": "Leise", "ru": "Тихий"],
    "pBalanced":    ["en": "Balanced", "zh": "均衡", "ja": "バランス", "ko": "균형",
                     "es": "Equilibrado", "fr": "Équilibré", "de": "Ausgewogen", "ru": "Баланс"],
    "pCool":        ["en": "Cool", "zh": "凉爽", "ja": "冷却重視", "ko": "시원함",
                     "es": "Frío", "fr": "Frais", "de": "Kühl", "ru": "Прохладный"],
    "installDone":  ["en": "Background service installed and running.", "zh": "后台服务已安装并运行。", "ja": "バックグラウンドサービスをインストールし実行中です。", "ko": "백그라운드 서비스가 설치되어 실행 중입니다.",
                     "es": "Servicio instalado y en ejecución.", "fr": "Service installé et en cours d'exécution.", "de": "Dienst installiert und aktiv.", "ru": "Служба установлена и работает."],
    "lowRange":     ["en": "Allow low speed and full stop (quieter)",
                     "zh": "允许低转速与停转（更安静）",
                     "ja": "低回転・停止を許可（より静か）",
                     "ko": "저속 및 정지 허용(더 조용함)",
                     "es": "Permitir baja velocidad y parada (más silencioso)",
                     "fr": "Autoriser basse vitesse et arrêt (plus silencieux)",
                     "de": "Niedrige Drehzahl und Stopp erlauben (leiser)",
                     "ru": "Разрешить низкие обороты и остановку (тише)"],
    "lowRangeHint": ["en": "Below the vendor minimum; only when temperature has margin and load is light. Fans return to normal range the moment it heats up.",
                     "zh": "低于厂商标称最低转速；仅在温度有富余且负载轻时启用，一旦升温立即回到常规区间。",
                     "ja": "メーカー公称の下限未満。温度に余裕があり負荷が軽いときのみ。昇温すれば直ちに通常域へ戻ります。",
                     "ko": "제조사 최저 회전수 미만. 온도 여유가 있고 부하가 가벼울 때만 적용되며, 온도가 오르면 즉시 정상 범위로 복귀합니다.",
                     "es": "Por debajo del mínimo del fabricante; solo con margen térmico y carga ligera. Vuelve al rango normal al calentarse.",
                     "fr": "Sous le minimum constructeur ; uniquement avec marge thermique et charge légère. Retour immédiat à la plage normale en cas de chauffe.",
                     "de": "Unter dem Herstellerminimum; nur bei Temperaturreserve und geringer Last. Bei Erwärmung sofort zurück in den Normalbereich.",
                     "ru": "Ниже минимума производителя; только при запасе по температуре и низкой нагрузке. При нагреве сразу возврат в обычный диапазон."],
    "tempUnit":     ["en": "Temperature unit", "zh": "温度单位", "ja": "温度の単位", "ko": "온도 단위",
                     "es": "Unidad de temperatura", "fr": "Unité de température", "de": "Temperatureinheit", "ru": "Единица температуры"],
    "unitAuto":     ["en": "System", "zh": "跟随系统", "ja": "システムに従う", "ko": "시스템 설정",
                     "es": "Sistema", "fr": "Système", "de": "System", "ru": "Как в системе"],
    "lgTemp":       ["en": "Temp", "zh": "温度", "ja": "温度", "ko": "온도",
                     "es": "Temp", "fr": "Temp", "de": "Temp", "ru": "Темп"],
    "lgCooling":    ["en": "Cooling", "zh": "散热", "ja": "放熱", "ko": "방열",
                     "es": "Disip.", "fr": "Dissip.", "de": "Kühlung", "ru": "Отвод"],
    "lgHeat":       ["en": "Heat", "zh": "产热", "ja": "発熱", "ko": "발열",
                     "es": "Calor", "fr": "Chaleur", "de": "Wärme", "ru": "Тепло"],
    "lgPower":      ["en": "Power", "zh": "功耗", "ja": "電力", "ko": "전력",
                     "es": "Cons.", "fr": "Conso", "de": "Leistung", "ru": "Мощн."],
    "lgRpm":        ["en": "RPM", "zh": "转速", "ja": "回転", "ko": "회전",
                     "es": "RPM", "fr": "RPM", "de": "U/min", "ru": "Об/м"],
    "lgSystem":     ["en": "System", "zh": "系统", "ja": "システム", "ko": "시스템",
                     "es": "Sistema", "fr": "Système", "de": "System", "ru": "Система"],
    "lgManual":     ["en": "Manual", "zh": "手动", "ja": "手動", "ko": "수동",
                     "es": "Manual", "fr": "Manuel", "de": "Manuell", "ru": "Ручной"],
    "heatIn":       ["en": "Heat produced", "zh": "产热量", "ja": "発熱量", "ko": "발열량",
                     "es": "Calor generado", "fr": "Chaleur produite", "de": "Wärmeerzeugung", "ru": "Тепловыделение"],
    "heatOut":      ["en": "Heat removed", "zh": "散热量", "ja": "放熱量", "ko": "방열량",
                     "es": "Calor disipado", "fr": "Chaleur évacuée", "de": "Wärmeabfuhr", "ru": "Теплоотвод"],
    "errLocked":    ["en": "Fan control locked — restart Mac to restore",
                     "zh": "风扇控制被系统锁定 · 重启 Mac 可恢复",
                     "ja": "ファン制御ロック中 · 再起動で復旧",
                     "ko": "팬 제어 잠김 · 재시동으로 복구",
                     "es": "Control bloqueado — reinicie el Mac",
                     "fr": "Contrôle verrouillé — redémarrez le Mac",
                     "de": "Lüftersteuerung gesperrt — Mac neu starten",
                     "ru": "Управление заблокировано — перезагрузите Mac"],
    "errYield":     ["en": "System holds fan control · auto-resumes",
                     "zh": "系统暂时接管风扇 · 稍后自动恢复",
                     "ja": "システムがファン制御中 · 自動再開",
                     "ko": "시스템이 팬 제어 중 · 자동 재개",
                     "es": "El sistema controla el ventilador · se reanudará",
                     "fr": "Système aux commandes · reprise auto",
                     "de": "System steuert Lüfter · setzt autom. fort",
                     "ru": "Система удерживает вентилятор · возобновится"],
    "waking":       ["en": "Resuming after wake…", "zh": "唤醒后恢复中…", "ja": "復帰処理中…", "ko": "절전 해제 후 복구 중…",
                     "es": "Reanudando tras suspensión…", "fr": "Reprise après veille…", "de": "Nach dem Aufwachen…", "ru": "Возобновление после сна…"],
    "errRetry":     ["en": "Fan write failed, retrying…", "zh": "风扇写入失败，重试中…",
                     "ja": "ファン書き込み失敗、再試行中…", "ko": "팬 쓰기 실패, 재시도 중…",
                     "es": "Error de escritura, reintentando…", "fr": "Échec d'écriture, nouvelle tentative…",
                     "de": "Schreibfehler, erneuter Versuch…", "ru": "Ошибка записи, повтор…"],
    "noData":       ["en": "—", "zh": "—", "ja": "—", "ko": "—", "es": "—", "fr": "—", "de": "—", "ru": "—"],
    "donate":       ["en": "Support Fanctl…", "zh": "赞赏支持…", "ja": "開発を支援…", "ko": "후원하기…",
                     "es": "Apoyar Fanctl…", "fr": "Soutenir Fanctl…", "de": "Fanctl unterstützen…", "ru": "Поддержать Fanctl…"],
    "donateIntro":  ["en": "Fanctl is free and open source, with no ads and no telemetry. A tip is entirely optional.",
                     "zh": "Fanctl 免费开源，没有广告也没有埋点。赞赏完全自愿，所有功能永久免费。",
                     "ja": "Fanctl は広告も計測もない無料のオープンソースです。支援は任意です。",
                     "ko": "Fanctl은 광고와 추적이 없는 무료 오픈소스입니다. 후원은 선택 사항입니다.",
                     "es": "Fanctl es libre y de código abierto, sin anuncios ni telemetría. La donación es opcional.",
                     "fr": "Fanctl est libre et open source, sans publicité ni télémétrie. Le don est facultatif.",
                     "de": "Fanctl ist frei und quelloffen, ohne Werbung und Telemetrie. Spenden sind freiwillig.",
                     "ru": "Fanctl — свободное ПО с открытым кодом, без рекламы и телеметрии. Донат необязателен."],
    "copyAddr":     ["en": "Copy", "zh": "复制", "ja": "コピー", "ko": "복사",
                     "es": "Copiar", "fr": "Copier", "de": "Kopieren", "ru": "Копировать"],
    "copied":       ["en": "Copied", "zh": "已复制", "ja": "コピーしました", "ko": "복사됨",
                     "es": "Copiado", "fr": "Copié", "de": "Kopiert", "ru": "Скопировано"],
    "openPage":     ["en": "Open full page", "zh": "打开完整页面", "ja": "全ページを開く", "ko": "전체 페이지 열기",
                     "es": "Abrir página", "fr": "Ouvrir la page", "de": "Seite öffnen", "ru": "Открыть страницу"],
    "uninstall":    ["en": "Uninstall Fanctl…", "zh": "卸载 Fanctl…", "ja": "Fanctl をアンインストール…", "ko": "Fanctl 제거…",
                     "es": "Desinstalar Fanctl…", "fr": "Désinstaller Fanctl…", "de": "Fanctl deinstallieren…", "ru": "Удалить Fanctl…"],
    "uninstallMsg": ["en": "This removes the background service, restores system fan control, and deletes Fanctl.",
                     "zh": "将移除后台服务、把风扇交还系统控制，并删除 Fanctl。",
                     "ja": "バックグラウンドサービスを削除し、ファン制御をシステムに戻して Fanctl を削除します。",
                     "ko": "백그라운드 서비스를 제거하고 팬 제어를 시스템에 반환한 뒤 Fanctl을 삭제합니다.",
                     "es": "Elimina el servicio, devuelve el control del ventilador al sistema y borra Fanctl.",
                     "fr": "Supprime le service, rend le contrôle du ventilateur au système et efface Fanctl.",
                     "de": "Entfernt den Dienst, gibt die Lüftersteuerung ans System zurück und löscht Fanctl.",
                     "ru": "Удаляет службу, возвращает управление вентилятором системе и стирает Fanctl."],
    "cancel":       ["en": "Cancel", "zh": "取消", "ja": "キャンセル", "ko": "취소",
                     "es": "Cancelar", "fr": "Annuler", "de": "Abbrechen", "ru": "Отмена"],
    "updateAvail":  ["en": "Update to v%@", "zh": "更新到 v%@", "ja": "v%@ に更新", "ko": "v%@로 업데이트",
                     "es": "Actualizar a v%@", "fr": "Mettre à jour vers v%@", "de": "Auf v%@ aktualisieren", "ru": "Обновить до v%@"],
    "checkUpdate":  ["en": "Check for Updates…", "zh": "检查更新…", "ja": "アップデートを確認…", "ko": "업데이트 확인…",
                     "es": "Buscar actualizaciones…", "fr": "Rechercher des mises à jour…", "de": "Nach Updates suchen…", "ru": "Проверить обновления…"],
    "upToDate":     ["en": "You're up to date.", "zh": "已是最新版本。", "ja": "最新バージョンです。", "ko": "최신 버전입니다.",
                     "es": "Estás actualizado.", "fr": "Vous êtes à jour.", "de": "Auf dem neuesten Stand.", "ru": "У вас последняя версия."],
    "newVer":       ["en": "New version available", "zh": "发现新版本", "ja": "新しいバージョンがあります", "ko": "새 버전이 있습니다",
                     "es": "Nueva versión disponible", "fr": "Nouvelle version disponible", "de": "Neue Version verfügbar", "ru": "Доступна новая версия"],
    "updateNow":    ["en": "Update Now", "zh": "立即更新", "ja": "今すぐ更新", "ko": "지금 업데이트",
                     "es": "Actualizar ahora", "fr": "Mettre à jour", "de": "Jetzt aktualisieren", "ru": "Обновить"],
    "updDownloading": ["en": "Downloading", "zh": "下载中", "ja": "ダウンロード中", "ko": "다운로드 중",
                     "es": "Descargando", "fr": "Téléchargement", "de": "Wird geladen", "ru": "Загрузка"],
    "updExtract":   ["en": "Extracting…", "zh": "解压中…", "ja": "展開中…", "ko": "압축 해제 중…",
                     "es": "Extrayendo…", "fr": "Extraction…", "de": "Entpacken…", "ru": "Распаковка…"],
    "updAuth":      ["en": "Waiting for authorization…", "zh": "等待授权…", "ja": "認証を待機中…", "ko": "승인 대기 중…",
                     "es": "Esperando autorización…", "fr": "En attente d'autorisation…", "de": "Warte auf Autorisierung…", "ru": "Ожидание авторизации…"],
    "updRestart":   ["en": "Update complete, restarting…", "zh": "更新完成，正在重启…", "ja": "更新完了、再起動中…", "ko": "업데이트 완료, 다시 시작 중…",
                     "es": "Actualizado, reiniciando…", "fr": "Terminé, redémarrage…", "de": "Fertig, Neustart…", "ru": "Готово, перезапуск…"],
    "updFailed":    ["en": "Update failed — please download manually from GitHub Releases.", "zh": "更新失败，请到 GitHub Releases 手动下载。",
                     "ja": "更新に失敗しました。GitHub Releases から手動でダウンロードしてください。", "ko": "업데이트 실패 — GitHub Releases에서 수동으로 다운로드하세요.",
                     "es": "Error al actualizar: descargue manualmente desde GitHub Releases.", "fr": "Échec de la mise à jour — téléchargez manuellement depuis GitHub Releases.",
                     "de": "Update fehlgeschlagen — bitte manuell von GitHub Releases laden.", "ru": "Не удалось обновить — скачайте вручную из GitHub Releases."],
    "checkFailed":  ["en": "Could not check for updates (network).", "zh": "检查更新失败（网络问题）。", "ja": "更新を確認できません（ネットワーク）。", "ko": "업데이트 확인 실패(네트워크).",
                     "es": "No se pudo comprobar (red).", "fr": "Vérification impossible (réseau).", "de": "Prüfung fehlgeschlagen (Netzwerk).", "ru": "Не удалось проверить (сеть)."],
    "language":     ["en": "Language", "zh": "语言", "ja": "言語", "ko": "언어",
                     "es": "Idioma", "fr": "Langue", "de": "Sprache", "ru": "Язык"],
    "langSystem":   ["en": "System Default", "zh": "跟随系统", "ja": "システムに従う", "ko": "시스템 기본값",
                     "es": "Predeterminado del sistema", "fr": "Défaut du système", "de": "Systemstandard", "ru": "Как в системе"],
    "settings":     ["en": "Settings", "zh": "设置", "ja": "設定", "ko": "설정",
                     "es": "Ajustes", "fr": "Réglages", "de": "Einstellungen", "ru": "Настройки"],
    "loginStart":   ["en": "Launch Fanctl at login", "zh": "登录时自动启动 Fanctl", "ja": "ログイン時に Fanctl を起動", "ko": "로그인 시 Fanctl 시작",
                     "es": "Iniciar Fanctl al iniciar sesión", "fr": "Lancer Fanctl à la connexion", "de": "Fanctl beim Anmelden starten", "ru": "Запускать Fanctl при входе"],
    "showPower":    ["en": "Show power in menu bar", "zh": "菜单栏同时显示功耗", "ja": "メニューバーに消費電力も表示", "ko": "메뉴 막대에 전력도 표시",
                     "es": "Mostrar consumo en la barra", "fr": "Afficher la consommation dans la barre", "de": "Leistung in Menüleiste anzeigen", "ru": "Показывать мощность в строке меню"],
    "showIcon":     ["en": "Show menu bar icon", "zh": "在菜单栏显示图标", "ja": "メニューバーにアイコンを表示", "ko": "메뉴 막대에 아이콘 표시",
                     "es": "Mostrar icono en la barra de menús", "fr": "Afficher l'icône dans la barre de menus", "de": "Symbol in der Menüleiste anzeigen", "ru": "Показывать значок в строке меню"],
    "hint":         ["en": "With the menu bar icon hidden, Fanctl runs as a Dock app — click its Dock icon to reopen this panel. Login item changes take effect at next login.",
                     "zh": "隐藏菜单栏图标后，Fanctl 转为程序坞应用，点按程序坞图标即可回到本面板；开机自启于下次登录生效。",
                     "ja": "メニューバーアイコンを隠すと Fanctl は Dock アプリとして動作します。Dock アイコンをクリックするとこのパネルに戻れます。ログイン項目は次回ログイン時に有効になります。",
                     "ko": "메뉴 막대 아이콘을 숨기면 Fanctl은 Dock 앱으로 실행됩니다. Dock 아이콘을 클릭하면 이 패널로 돌아옵니다. 로그인 항목은 다음 로그인부터 적용됩니다.",
                     "es": "Con el icono oculto, Fanctl funciona como app del Dock: haga clic en su icono del Dock para volver a este panel. El inicio de sesión se aplica en el próximo inicio.",
                     "fr": "Icône masquée, Fanctl fonctionne comme app du Dock : cliquez sur son icône du Dock pour rouvrir ce panneau. Le démarrage à la connexion prend effet à la prochaine session.",
                     "de": "Bei ausgeblendetem Menüleistensymbol läuft Fanctl als Dock-App — klicken Sie auf das Dock-Symbol, um dieses Panel zu öffnen. Anmeldeobjekte gelten ab der nächsten Anmeldung.",
                     "ru": "Если значок скрыт, Fanctl работает как приложение Dock — щёлкните его значок в Dock, чтобы открыть панель. Автозапуск вступит в силу при следующем входе."],
    "installTitle": ["en": "Install Fanctl Background Service", "zh": "安装 Fanctl 后台服务", "ja": "Fanctl バックグラウンドサービスをインストール", "ko": "Fanctl 백그라운드 서비스 설치",
                     "es": "Instalar el servicio de Fanctl", "fr": "Installer le service Fanctl", "de": "Fanctl-Hintergrunddienst installieren", "ru": "Установка фоновой службы Fanctl"],
    "updateTitle":  ["en": "Update Fanctl Background Service", "zh": "更新 Fanctl 后台服务", "ja": "Fanctl サービスを更新", "ko": "Fanctl 서비스 업데이트",
                     "es": "Actualizar el servicio de Fanctl", "fr": "Mettre à jour le service Fanctl", "de": "Fanctl-Dienst aktualisieren", "ru": "Обновление службы Fanctl"],
    "installMsg":   ["en": "Fan control requires a privileged background service (installed once, runs at boot). Installs: smcfan, fanctld and its launch item.",
                     "zh": "风扇控制需要一个以管理员权限运行的后台服务（安装一次，开机自启）。安装内容：smcfan、fanctld 及其启动项。",
                     "ja": "ファン制御には管理者権限のバックグラウンドサービスが必要です（1回のインストールで起動時に実行）。インストール内容：smcfan、fanctld と起動項目。",
                     "ko": "팬 제어에는 관리자 권한의 백그라운드 서비스가 필요합니다(한 번 설치, 부팅 시 실행). 설치 항목: smcfan, fanctld 및 시작 항목.",
                     "es": "El control del ventilador requiere un servicio con privilegios (se instala una vez, se ejecuta al arrancar). Instala: smcfan, fanctld y su elemento de inicio.",
                     "fr": "Le contrôle du ventilateur nécessite un service privilégié (installé une fois, lancé au démarrage). Installe : smcfan, fanctld et son élément de démarrage.",
                     "de": "Die Lüftersteuerung benötigt einen privilegierten Hintergrunddienst (einmalige Installation, startet beim Booten). Installiert: smcfan, fanctld und das Startobjekt.",
                     "ru": "Для управления вентилятором нужна привилегированная фоновая служба (устанавливается один раз, запускается при загрузке). Устанавливает: smcfan, fanctld и элемент запуска."],
    "installBtn":   ["en": "Install", "zh": "安装", "ja": "インストール", "ko": "설치", "es": "Instalar", "fr": "Installer", "de": "Installieren", "ru": "Установить"],
    "updateBtn":    ["en": "Update", "zh": "更新", "ja": "更新", "ko": "업데이트", "es": "Actualizar", "fr": "Mettre à jour", "de": "Aktualisieren", "ru": "Обновить"],
    "laterBtn":     ["en": "Not Now", "zh": "暂不", "ja": "後で", "ko": "나중에", "es": "Ahora no", "fr": "Plus tard", "de": "Später", "ru": "Не сейчас"],
    "failTitle":    ["en": "Installation Incomplete", "zh": "安装未完成", "ja": "インストール未完了", "ko": "설치 미완료",
                     "es": "Instalación incompleta", "fr": "Installation incomplète", "de": "Installation unvollständig", "ru": "Установка не завершена"],
    "failMsg":      ["en": "Cancelled or failed. Retry anytime via \"Install / Update Service…\" in the menu.",
                     "zh": "已取消或安装出错。可稍后从菜单「安装 / 更新后台服务…」重试。",
                     "ja": "キャンセルまたは失敗しました。メニューの「サービスをインストール / 更新…」から再試行できます。",
                     "ko": "취소되었거나 실패했습니다. 메뉴의 \"서비스 설치 / 업데이트…\"에서 다시 시도하세요.",
                     "es": "Cancelado o con error. Reintente desde \"Instalar / actualizar servicio…\" en el menú.",
                     "fr": "Annulé ou échoué. Réessayez via « Installer / mettre à jour le service… » dans le menu.",
                     "de": "Abgebrochen oder fehlgeschlagen. Über \"Dienst installieren / aktualisieren…\" im Menü erneut versuchen.",
                     "ru": "Отменено или произошла ошибка. Повторите через «Установить / обновить службу…» в меню."],
    // ---- v2.8 界面重做新增 ----
    "segSmart":     ["en": "Smart", "zh": "智能", "ja": "スマート", "ko": "스마트",
                     "es": "Inteligente", "fr": "Intelligent", "de": "Intelligent", "ru": "Умный"],
    "segManual":    ["en": "Manual", "zh": "手动", "ja": "手動", "ko": "수동",
                     "es": "Manual", "fr": "Manuel", "de": "Manuell", "ru": "Ручной"],
    "segSystem":    ["en": "System", "zh": "系统", "ja": "システム", "ko": "시스템",
                     "es": "Sistema", "fr": "Système", "de": "System", "ru": "Система"],
    "modeDegraded": ["en": "System holding fans", "zh": "系统暂时接管", "ja": "システムが一時制御中", "ko": "시스템 일시 제어 중",
                     "es": "Sistema al mando", "fr": "Système aux commandes", "de": "System übernimmt", "ru": "Система управляет"],
    "modeError":    ["en": "Service error", "zh": "服务异常", "ja": "サービスエラー", "ko": "서비스 오류",
                     "es": "Error del servicio", "fr": "Erreur du service", "de": "Dienstfehler", "ru": "Ошибка службы"],
    "pillStale":    ["en": "No recent data", "zh": "数据过期", "ja": "データ期限切れ", "ko": "오래된 데이터",
                     "es": "Datos obsoletos", "fr": "Données périmées", "de": "Daten veraltet", "ru": "Данные устарели"],
    "bannerCmdFail": ["en": "Can't send commands to the background service. Please reinstall / update it.",
                     "zh": "无法向后台服务发送指令，请重新安装/更新后台服务",
                     "ja": "バックグラウンドサービスにコマンドを送れません。再インストール／更新してください。",
                     "ko": "백그라운드 서비스에 명령을 보낼 수 없습니다. 다시 설치/업데이트하세요.",
                     "es": "No se pueden enviar órdenes al servicio. Reinstálelo o actualícelo.",
                     "fr": "Impossible d'envoyer des commandes au service. Réinstallez-le ou mettez-le à jour.",
                     "de": "Befehle erreichen den Dienst nicht. Bitte neu installieren / aktualisieren.",
                     "ru": "Не удаётся отправить команды службе. Переустановите или обновите её."],
    "bannerVerOld": ["en": "Background service is out of date (%@ → %@). Click to update.",
                     "zh": "后台服务版本较旧（%@ → %@），点此更新",
                     "ja": "サービスが古いバージョンです（%@ → %@）。クリックで更新",
                     "ko": "백그라운드 서비스가 오래되었습니다(%@ → %@). 클릭하여 업데이트",
                     "es": "El servicio está desactualizado (%@ → %@). Haga clic para actualizar.",
                     "fr": "Le service est obsolète (%@ → %@). Cliquez pour mettre à jour.",
                     "de": "Dienst ist veraltet (%@ → %@). Zum Aktualisieren klicken.",
                     "ru": "Служба устарела (%@ → %@). Нажмите, чтобы обновить."],
    "bannerVerNewer": ["en": "Background service (%@) is newer than this app (%@). Please update the app.",
                     "zh": "后台服务（%@）比应用（%@）新，请更新应用",
                     "ja": "サービス（%@）がアプリ（%@）より新しいです。アプリを更新してください",
                     "ko": "서비스(%@)가 앱(%@)보다 최신입니다. 앱을 업데이트하세요",
                     "es": "El servicio (%@) es más nuevo que la app (%@). Actualice la app.",
                     "fr": "Le service (%@) est plus récent que l'app (%@). Mettez l'app à jour.",
                     "de": "Dienst (%@) ist neuer als die App (%@). Bitte App aktualisieren.",
                     "ru": "Служба (%@) новее приложения (%@). Обновите приложение."],
    "verLegacy":    ["en": "old version", "zh": "旧版", "ja": "旧版", "ko": "구버전",
                     "es": "versión antigua", "fr": "ancienne version", "de": "alte Version", "ru": "старая версия"],
    "bannerStale":  ["en": "Background service stopped responding (data is stale).",
                     "zh": "后台服务已停止响应（数据已过期）",
                     "ja": "サービスが応答していません（データ期限切れ）",
                     "ko": "백그라운드 서비스가 응답하지 않습니다(오래된 데이터).",
                     "es": "El servicio dejó de responder (datos obsoletos).",
                     "fr": "Le service ne répond plus (données périmées).",
                     "de": "Dienst reagiert nicht mehr (Daten veraltet).",
                     "ru": "Служба не отвечает (данные устарели)."],
    "fix":          ["en": "Fix", "zh": "修复", "ja": "修復", "ko": "복구",
                     "es": "Reparar", "fr": "Réparer", "de": "Beheben", "ru": "Исправить"],
    "keepRunning":  ["en": "Keep controlling fans after quit", "zh": "退出后继续在后台控温", "ja": "終了後もバックグラウンドで制御",
                     "ko": "종료 후에도 백그라운드에서 제어", "es": "Seguir controlando al salir", "fr": "Continuer après avoir quitté",
                     "de": "Nach dem Beenden weiterregeln", "ru": "Управлять после выхода"],
    "keepRunningHint": ["en": "When off, quitting Fanctl hands the fans back to macOS; smart control resumes at next launch.",
                     "zh": "关闭时，退出 Fanctl 会把风扇交还系统，下次打开自动恢复智能调速。",
                     "ja": "オフの場合、Fanctl を終了するとファンをシステムに戻し、次回起動時にスマート制御を再開します。",
                     "ko": "끄면 Fanctl 종료 시 팬을 시스템에 돌려주고, 다음 실행 시 스마트 제어를 재개합니다.",
                     "es": "Si está desactivado, al salir el ventilador vuelve al sistema; el control inteligente se reanuda al abrir Fanctl.",
                     "fr": "Désactivé : quitter Fanctl rend les ventilateurs au système ; la régulation reprend au prochain lancement.",
                     "de": "Aus: Beim Beenden übernimmt macOS die Lüfter; die Regelung startet beim nächsten Öffnen wieder.",
                     "ru": "Если выключено, при выходе вентиляторы возвращаются системе; умное управление возобновится при запуске."],
    "quitHandBack": ["en": "Quit Fanctl (Return Fans to System)", "zh": "退出 Fanctl（风扇交还系统）", "ja": "Fanctl を終了（ファンをシステムに戻す）",
                     "ko": "Fanctl 종료(팬을 시스템에 반환)", "es": "Salir de Fanctl (ventilador al sistema)",
                     "fr": "Quitter Fanctl (ventilateurs au système)", "de": "Fanctl beenden (Lüfter ans System)",
                     "ru": "Выйти (вентиляторы — системе)"],
    "quitKeep":     ["en": "Quit Fanctl (Keep Controlling Fans)", "zh": "退出 Fanctl（后台继续控温）", "ja": "Fanctl を終了（バックグラウンドで継続）",
                     "ko": "Fanctl 종료(백그라운드에서 계속 제어)", "es": "Salir de Fanctl (seguir en segundo plano)",
                     "fr": "Quitter Fanctl (continuer en arrière-plan)", "de": "Fanctl beenden (im Hintergrund weiter)",
                     "ru": "Выйти из Fanctl (управление в фоне)"],
    "more":         ["en": "More", "zh": "更多", "ja": "その他", "ko": "더 보기", "es": "Más", "fr": "Plus", "de": "Mehr", "ru": "Ещё"],
    "website":      ["en": "Website", "zh": "官网", "ja": "Webサイト", "ko": "웹사이트", "es": "Sitio web", "fr": "Site web", "de": "Website", "ru": "Сайт"],
    "feedbackShort": ["en": "Feedback", "zh": "反馈", "ja": "フィードバック", "ko": "피드백", "es": "Opinión", "fr": "Avis", "de": "Feedback", "ru": "Отзыв"],
    "checkUpdateShort": ["en": "Updates", "zh": "检查更新", "ja": "アップデート", "ko": "업데이트 확인", "es": "Actualizar", "fr": "Mises à jour", "de": "Updates", "ru": "Обновления"],
    "svcLabel":     ["en": "Service", "zh": "后台服务", "ja": "サービス", "ko": "서비스", "es": "Servicio", "fr": "Service", "de": "Dienst", "ru": "Служба"],
    "targetTemp":   ["en": "Target", "zh": "目标温度", "ja": "目標温度", "ko": "목표 온도", "es": "Objetivo", "fr": "Cible", "de": "Zieltemp.", "ru": "Цель"],
    "statFan":      ["en": "Fan", "zh": "风扇", "ja": "ファン", "ko": "팬", "es": "Ventilador", "fr": "Ventilateur", "de": "Lüfter", "ru": "Вентилятор"],
    "statFanSpeed": ["en": "Fan Speed", "zh": "风扇转速", "ja": "ファン回転数", "ko": "팬 속도",
                     "es": "Ventilador", "fr": "Ventilateur", "de": "Lüfter", "ru": "Вентилятор"],
    "statPower":    ["en": "Power", "zh": "功耗", "ja": "電力", "ko": "전력", "es": "Consumo", "fr": "Conso.", "de": "Leistung", "ru": "Мощность"],
    "fanControl":   ["en": "Fan Control", "zh": "风扇控制", "ja": "ファン制御", "ko": "팬 제어", "es": "Control del ventilador",
                     "fr": "Contrôle du ventilateur", "de": "Lüftersteuerung", "ru": "Управление вентилятором"],
]

struct Sample { let ts, temp: Double; let rpm: Double?; let w: Double; let mode: String; let pf: String }

// MARK: - 状态模型（status.json）

struct FanStatus {
    var mode: String
    var temp: Double?, power: Double?, rpm: Double?, act: Double?
    var target: Double?, chargeW: Double?
    var profile: String
    var err: String?
    var ver: String?
    var pausedBy: String?
    var ts: Double
    /// 超过 90 秒没有新状态：服务大概率已停（电池模式 30 秒一写，不会误判）
    var stale: Bool { Date().timeIntervalSince1970 - ts > 90 }
    var isSmart: Bool { mode == "manual" || mode == "auto" }
    /// 可接受转速/模式操控：电池、错误、数据过期时禁用
    var controllable: Bool { !stale && mode != "battery" && mode != "error" }
}

private func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }   // NSNull → nil

/// 读 status.json，并把机型相关参数回填到全局（菜单/面板/快照共用）
func readStatus() -> FanStatus? {
    guard let data = FileManager.default.contents(atPath: statusPath),
          let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    if let g = num(j["ffGain"]), g > 1 { ffGain = g }
    if let lr = j["lowRange"] as? NSNumber { lowRangeOn = lr.boolValue }
    if let sf = num(j["spinFloor"]), sf > 0 { spinFloor = sf }
    if let tm = j["thermal"] as? [String: Any],
       let k0 = num(tm["k0"]), let k1 = num(tm["k1"]), let ta = num(tm["tamb"]) {
        thermal = ThermalModel(k0: k0, k1: k1, tamb: ta, n: (tm["n"] as? NSNumber)?.intValue ?? 0)
    } else if j["thermal"] is NSNull { thermal = nil }
    if let mn = num(j["fanMin"]), let mx = num(j["fanMax"]), mx > mn {
        fanMin = mn; fanMax = mx; rpmAxisMax = (mx / 1000).rounded(.up) * 1000
    }
    targetTemp = num(j["target"])
    return FanStatus(mode: j["mode"] as? String ?? "?",
                     temp: num(j["temp"]), power: num(j["power"]), rpm: num(j["rpm"]), act: num(j["act"]),
                     target: num(j["target"]), chargeW: num(j["chargeW"]),
                     profile: j["profile"] as? String ?? "balanced",
                     err: j["err"] as? String,
                     ver: (j["ver"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                     pausedBy: j["pausedBy"] as? String,
                     ts: num(j["ts"]) ?? 0)
}

/// 模式分段：0 智能 / 1 手动 / 2 系统 / -1 无（未知、过期、系统暂管等）
func modeSegIndex(_ st: FanStatus?) -> Int {
    guard let st, !st.stale else { return -1 }
    switch st.mode {
    case "manual", "auto":    return 0
    case "custom":            return 1
    case "paused", "battery": return 2     // paused 含 pausedBy=quit：按系统调度显示
    default:                  return -1
    }
}

func modeColor(_ mode: String) -> NSColor {
    switch mode {
    case "manual":  return .systemBlue
    case "auto":    return .systemTeal
    case "custom":  return .systemOrange
    case "battery": return .systemGreen
    case "waking", "degraded": return .systemYellow
    case "error":   return .systemRed
    default:        return .systemGray
    }
}

func profileName(_ pf: String) -> String {
    switch pf {
    case "quiet": return T("pQuiet")
    case "cool":  return T("pCool")
    default:      return T("pBalanced")
    }
}

func modeName(_ mode: String, rpm: Double, profile: String = "balanced") -> String {
    switch mode {
    case "manual":  return T("smart") + " · " + profileName(profile)
    case "auto":    return T("smartStandby")
    case "custom":  return "\(T("manual")) · \(Int(rpm)) RPM"
    case "paused":  return T("systemSched")
    case "waking":   return T("waking")
    case "degraded": return T("modeDegraded")
    case "battery": return T("batteryMode")
    case "error":   return T("modeError")
    default:        return mode
    }
}

/// 状态胶囊：颜色 + 文案 + 放不下时的短文案（长语言下"智能调速 · 均衡"会被截断）
func statusPill(_ st: FanStatus?) -> (NSColor, String, String) {
    guard let st else { return (.systemRed, T("svcDown"), T("svcDown")) }
    if st.stale { return (.systemGray, T("pillStale"), T("pillStale")) }
    let full = modeName(st.mode, rpm: st.rpm ?? 0, profile: st.profile)
    let short: String
    switch st.mode {
    case "manual": short = T("segSmart") + " · " + profileName(st.profile)
    case "custom": short = "\(T("segManual")) · \(Int(st.rpm ?? 0)) RPM"
    default:       short = full
    }
    return (modeColor(st.mode), full, short)
}

extension NSMenuItem {
    /// 仅在文本真正变化时赋值：菜单项标脏会导致 macOS 重算整块毛玻璃背景
    func setTitleIfChanged(_ s: String) { if title != s { title = s } }
}

extension NSTextField {
    func setStringIfChanged(_ s: String) { if stringValue != s { stringValue = s } }
    func setAttrIfChanged(_ s: NSAttributedString) { if attributedStringValue != s { attributedStringValue = s } }
}

func errText(_ code: String) -> String {
    switch code {
    case "fan_control_locked": return T("errLocked")
    case "fan_control_yield":  return T("errYield")
    case "fan_control_retry":  return T("errRetry")
    default:                   return code
    }
}

// MARK: - 界面小工具

func sfSymbol(_ name: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
              color: NSColor? = nil) -> NSImage? {
    guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
    var cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
    if let color { cfg = cfg.applying(NSImage.SymbolConfiguration(paletteColors: [color])) }
    return img.withSymbolConfiguration(cfg)
}

func makeLabel(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular,
               color: NSColor = .labelColor, mono: Bool = false) -> NSTextField {
    let l = NSTextField(labelWithString: s)
    l.font = mono ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    l.translatesAutoresizingMaskIntoConstraints = false
    return l
}

/// 多行说明文字：必须给 preferredMaxLayoutWidth，Auto Layout 才能算出正确高度（不截断）
func makeWrapLabel(_ s: String, size: CGFloat, color: NSColor = .secondaryLabelColor,
                   width: CGFloat, weight: NSFont.Weight = .regular) -> NSTextField {
    let l = NSTextField(wrappingLabelWithString: s)
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.isSelectable = false
    l.preferredMaxLayoutWidth = width
    l.translatesAutoresizingMaskIntoConstraints = false
    l.setContentCompressionResistancePriority(.required, for: .vertical)
    return l
}

func hStack(_ views: [NSView], spacing: CGFloat = 8,
            align: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
    let s = NSStackView(views: views)
    s.orientation = .horizontal
    s.alignment = align
    s.spacing = spacing
    s.distribution = .fill
    s.translatesAutoresizingMaskIntoConstraints = false
    return s
}

func vStack(_ views: [NSView], spacing: CGFloat = 6,
            align: NSLayoutConstraint.Attribute = .leading) -> NSStackView {
    let s = NSStackView(views: views)
    s.orientation = .vertical
    s.alignment = align
    s.spacing = spacing
    s.distribution = .fill
    s.translatesAutoresizingMaskIntoConstraints = false
    return s
}

/// 弹性占位：放在 hStack 里把两侧内容推开
func flexSpacer() -> NSView {
    let v = NSView()
    v.translatesAutoresizingMaskIntoConstraints = false
    v.setContentHuggingPriority(.init(1), for: .horizontal)
    v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    return v
}

/// 让 stack 的子视图撑满父 stack 宽度（NSStackView 竖排默认只按内容宽度排）
func pinWidth(_ v: NSView, to s: NSView, inset: CGFloat = 0) {
    v.widthAnchor.constraint(equalTo: s.widthAnchor, constant: -inset).isActive = true
}

func isDark(_ v: NSView) -> Bool {
    v.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
}

/// 0.5pt 细分隔线（draw 绘制：深浅色切换自动重绘，快照也能渲染）
final class HairlineView: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 1) }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.midY - 0.25, width: bounds.width, height: 0.5).fill()
    }
}

/// 卡片容器：圆角 12、半透明底、0.5pt 描边。
/// 选用 draw() 而不是 layer.backgroundColor：动态系统色在 draw 时按当前外观解析，
/// 深浅色切换由 AppKit 自动重绘；cacheDisplay 快照也能完整渲染（layer 属性渲染不出来）。
final class CardView: NSView {
    let stack: NSStackView
    static let pad: CGFloat = 14

    init(_ views: [NSView], spacing: CGFloat = 12) {
        stack = vStack(views, spacing: spacing)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let p = CardView.pad
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: p),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -p),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: p),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -p),
        ])
        for v in views { pinWidth(v, to: stack) }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.25, dy: 0.25)
        let path = NSBezierPath(roundedRect: r, xRadius: 12, yRadius: 12)
        // 注意 withAlphaComponent 是"替换"透明度而非相乘：深色用 labelColor(白) 6% 叠加
        (isDark(self) ? NSColor.labelColor.withAlphaComponent(0.06)
                      : NSColor.controlBackgroundColor.withAlphaComponent(0.78)).setFill()
        path.fill()
        path.lineWidth = 0.5
        NSColor.separatorColor.setStroke()
        path.stroke()
    }
}

/// 状态胶囊：小圆点 + 模式文案
final class StatusPill: NSView {
    private(set) var color: NSColor = .systemGray
    private(set) var text = ""
    var fontSize: CGFloat = 11
    var maxWidth: CGFloat = 220
    private var font: NSFont { .systemFont(ofSize: fontSize, weight: .medium) }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.init(700), for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ c: NSColor, _ full: String, short: String? = nil) {
        var t = full
        if let short, textWidth(full) + 31 > maxWidth { t = short }
        guard c != color || t != text else { return }
        color = c
        if t != text { text = t; toolTip = full; invalidateIntrinsicContentSize() }
        needsDisplay = true
    }

    private func textWidth(_ s: String) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: font]).width)
    }

    override var intrinsicContentSize: NSSize {
        let w = textWidth(text)
        return NSSize(width: min(maxWidth, w + 8 + 7 + 6 + 10), height: ceil(fontSize + 10))
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        let cap = NSBezierPath(roundedRect: b, xRadius: b.height / 2, yRadius: b.height / 2)
        color.withAlphaComponent(isDark(self) ? 0.22 : 0.14).setFill()
        cap.fill()
        let d: CGFloat = 7
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 8, y: b.midY - d / 2, width: d, height: d)).fill()
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor,
                                                    .paragraphStyle: para]
        let th = ceil(font.ascender - font.descender)
        let x: CGFloat = 8 + d + 5
        (text as NSString).draw(with: NSRect(x: x, y: b.midY - th / 2 - font.descender, width: b.width - x - 8, height: th),
                                options: [.truncatesLastVisibleLine], attributes: attrs)
    }
}

/// 统计块：小标签 + 数值
final class StatBlock: NSStackView {
    let title: NSTextField
    let value: NSTextField

    init(_ t: String, titleSize: CGFloat, valueSize: CGFloat, align: NSLayoutConstraint.Attribute) {
        title = makeLabel(t, size: titleSize, color: .secondaryLabelColor)
        value = makeLabel(T("noData"), size: valueSize, weight: .medium, mono: true)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = align
        spacing = 1
        translatesAutoresizingMaskIntoConstraints = false
        addArrangedSubview(title)
        addArrangedSubview(value)
        if align == .trailing { title.alignment = .right; value.alignment = .right }
        // 等宽列优先：标题过长时截断（悬停看全文），不撑破 fillEqually
        title.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        title.toolTip = t
    }
    required init?(coder: NSCoder) { fatalError() }

    func setText(_ s: String) {
        let size = value.font?.pointSize ?? 13
        setAttr(NSAttributedString(string: s, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium),
            .foregroundColor: NSColor.labelColor]))
    }

    func setAttr(_ a: NSAttributedString) { value.setAttrIfChanged(a) }

    /// 功耗 + 充电（bolt 图标 + 充电瓦数）
    func setPower(_ w: Double?, charge: Double?) {
        let size = value.font?.pointSize ?? 13
        let f = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
        let s = NSMutableAttributedString(string: w.map { String(format: "%.1f W", $0) } ?? T("noData"),
                                          attributes: [.font: f, .foregroundColor: NSColor.labelColor])
        if let c = charge, let bolt = sfSymbol("bolt.fill", size: size * 0.8, weight: .semibold, color: .systemGreen) {
            let att = NSTextAttachment()
            att.image = bolt
            att.bounds = NSRect(x: 0, y: -1, width: bolt.size.width, height: bolt.size.height)
            s.append(NSAttributedString(string: "  ", attributes: [.font: f]))
            s.append(NSAttributedString(attachment: att))
            s.append(NSAttributedString(string: String(format: "%.0f W", c), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: size * 0.85, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor]))
        }
        setAttr(s)
    }
}

/// 大号温度：数字 + 小号单位
func tempAttr(_ c: Double?, big: CGFloat, small: CGFloat) -> NSAttributedString {
    let s = NSMutableAttributedString()
    let bf = NSFont.monospacedDigitSystemFont(ofSize: big, weight: .semibold)
    guard let c else {
        s.append(NSAttributedString(string: "—", attributes: [.font: bf, .foregroundColor: NSColor.tertiaryLabelColor]))
        return s
    }
    s.append(NSAttributedString(string: String(format: "%.1f", tDisp(c)),
                                attributes: [.font: bf, .foregroundColor: NSColor.labelColor]))
    s.append(NSAttributedString(string: " " + tUnit(), attributes: [
        .font: NSFont.systemFont(ofSize: small, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]))
    return s
}

// MARK: - 警示横幅

enum AlertAction { case none, install, updateService, updateApp }

struct UIAlert: Equatable {
    let id: String
    let text: String
    let actionTitle: String?
    let action: AlertAction
}

/// 浅琥珀底 + 三角警示图标 + 文案（+ 右侧操作字样）。整块可点。
final class BannerView: NSView {
    private let icon = NSImageView()
    private let label: NSTextField
    private let actionLabel: NSTextField
    private let width: CGFloat
    private(set) var alert: UIAlert?
    var onClick: ((AlertAction) -> Void)?

    init(width: CGFloat, fontSize: CGFloat) {
        self.width = width
        label = makeWrapLabel("", size: fontSize, color: .labelColor, width: width - 60)
        label.maximumNumberOfLines = 3
        actionLabel = makeLabel("", size: fontSize, weight: .semibold, color: .controlAccentColor)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        icon.image = sfSymbol("exclamationmark.triangle.fill", size: fontSize + 1, weight: .medium, color: .systemOrange)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setContentHuggingPriority(.required, for: .horizontal)
        actionLabel.setContentHuggingPriority(.required, for: .horizontal)
        actionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        for v in [icon, label, actionLabel] { addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            actionLabel.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
            actionLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            actionLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            widthAnchor.constraint(equalToConstant: width),
        ])
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// 返回布局是否变化（菜单里需要据此重算 item 高度）
    @discardableResult
    func configure(_ a: UIAlert?) -> Bool {
        guard a != alert else { return false }
        alert = a
        isHidden = (a == nil)
        guard let a else { return true }
        label.stringValue = a.text
        actionLabel.stringValue = a.actionTitle ?? ""
        actionLabel.isHidden = (a.actionTitle == nil)
        let aw = a.actionTitle == nil ? 0 : ceil(actionLabel.intrinsicContentSize.width) + 8
        label.preferredMaxLayoutWidth = width - 10 - 18 - 8 - aw - 10
        toolTip = a.text
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: 8, yRadius: 8)
        (isDark(self) ? NSColor.systemOrange.withAlphaComponent(0.16)
                      : NSColor.systemYellow.withAlphaComponent(0.20)).setFill()
        path.fill()
        path.lineWidth = 0.5
        NSColor.systemOrange.withAlphaComponent(0.45).setStroke()
        path.stroke()
    }

    override func resetCursorRects() {
        if let a = alert, a.action != .none { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseUp(with event: NSEvent) {
        guard let a = alert, a.action != .none,
              bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?(a.action)
    }
    override func mouseDown(with event: NSEvent) {}       // 吞掉，避免菜单把按下当作选中
}

// MARK: - 图表时间窗（菜单与面板共享同一个选择）

extension Notification.Name {
    static let fanctlChartWindow = Notification.Name("io.fanctl.chartWindowChanged")
}

final class ChartWindowModel: NSObject {
    static let shared = ChartWindowModel()
    let options: [(String, Double)] = [(T("win10"), 600), (T("win30"), 1800), (T("win1h"), 3600), (T("win2h"), 7200)]
    private(set) var windowSec: Double = {
        let v = UserDefaults.standard.integer(forKey: "chartWindow")
        return [600, 1800, 3600, 7200].contains(v) ? Double(v) : 1800
    }()
    private let controls = NSHashTable<NSSegmentedControl>.weakObjects()

    var title: String { options.first { $0.1 == windowSec }?.0 ?? "" }

    func makeControl(size: NSControl.ControlSize) -> NSSegmentedControl {
        let s = NSSegmentedControl(labels: options.map { $0.0 }, trackingMode: .selectOne,
                                   target: self, action: #selector(changed(_:)))
        s.controlSize = size
        s.font = .systemFont(ofSize: NSFont.systemFontSize(for: size))
        s.selectedSegment = options.firstIndex { $0.1 == windowSec } ?? 1
        s.translatesAutoresizingMaskIntoConstraints = false
        s.setContentHuggingPriority(.required, for: .horizontal)
        controls.add(s)
        return s
    }

    @objc func changed(_ s: NSSegmentedControl) {
        guard s.selectedSegment >= 0 else { return }
        windowSec = options[s.selectedSegment].1
        UserDefaults.standard.set(Int(windowSec), forKey: "chartWindow")
        for c in controls.allObjects where c !== s { c.selectedSegment = s.selectedSegment }
        NotificationCenter.default.post(name: .fanctlChartWindow, object: nil)
    }
}

// MARK: - 温度/转速历史曲线（只画图与图例；标题与时间窗控件在外部容器）

final class ChartView: NSView {
    var samples: [Sample] = []
    var windowSec: Double { ChartWindowModel.shared.windowSec }

    private let padL: CGFloat = 30, padR: CGFloat = 30, padT: CGFloat = 6, padB: CGFloat = 34

    override init(frame: NSRect) {
        super.init(frame: frame)
        NotificationCenter.default.addObserver(self, selector: #selector(windowChanged),
                                               name: .fanctlChartWindow, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc func windowChanged() {
        lastSignature = ""
        reload()
    }

    private var cache: [Sample] = []
    private var cacheOffset: UInt64 = 0
    private var lastSignature = ""

    func forceRedraw() { lastSignature = ""; reload(force: true); needsDisplay = true }

    private func parse(_ text: Substring) -> [Sample] {
        text.split(separator: "\n").compactMap { line in
            guard let d = line.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let ts = (o["ts"] as? NSNumber)?.doubleValue,
                  let t  = (o["temp"] as? NSNumber)?.doubleValue, t > 1 else { return nil }
            return Sample(ts: ts, temp: t,
                          rpm: (o["rpm"] as? NSNumber)?.doubleValue,
                          w: (o["w"] as? NSNumber)?.doubleValue ?? 0,
                          mode: o["mode"] as? String ?? "auto",
                          pf: o["pf"] as? String ?? "balanced")
        }
    }

    /// 增量读取：只解析自上次以来新增的字节；文件被修剪（变小）时才全量重读。
    /// 视图不可见时直接返回：置 needsDisplay 会让系统重算整块毛玻璃背景，代价极高。
    /// force：menuWillOpen 等"窗口即将可见"的时点必须传 true——那一刻 window 还是
    /// nil/不可见，普通守卫会把这次刷新变成静默空操作，首帧就会画出上次打开的旧缓存
    /// （曲线挤在左侧、右侧空一截，直到 6s 后 fastTimer 才追上）。
    func reload(force: Bool = false) {
        if !force {
            guard let win = window, win.isVisible, win.occlusionState.contains(.visible) else { return }
        }
        let fm = FileManager.default
        let size = ((try? fm.attributesOfItem(atPath: historyPath))?[.size] as? NSNumber)?.uint64Value ?? 0
        if size < cacheOffset { cache = []; cacheOffset = 0 }
        if size > cacheOffset, let fh = FileHandle(forReadingAtPath: historyPath) {
            defer { try? fh.close() }
            try? fh.seek(toOffset: cacheOffset)
            if let data = try? fh.readToEnd(), let text = String(data: data, encoding: .utf8) {
                // 末行可能只写了一半，留到下次再解析
                if let lastNL = text.lastIndex(of: "\n") {
                    cache += parse(text[text.startIndex..<lastNL])
                    cacheOffset += UInt64(text[text.startIndex...lastNL].utf8.count)
                }
            }
        }
        if cache.count > 6000 { cache.removeFirst(cache.count - 4800) }
        let sig = "\(cache.count)-\(cache.last?.ts ?? 0)-\(windowSec)"
        if sig == lastSignature { return }        // 无新样本：不重绘，避免整块毛玻璃重算
        lastSignature = sig
        let cutoff = Date().timeIntervalSince1970 - windowSec
        samples = cache.filter { $0.ts >= cutoff }
        // 时间戳必须单调：并发写入/文件修剪可能造成乱序，排序去重后再绘制，
        // 否则样条会出现"向后回勾"的非物理曲线
        samples.sort { $0.ts < $1.ts }
        var dedup: [Sample] = []
        for smp in samples where dedup.last.map({ smp.ts > $0.ts }) ?? true {
            dedup.append(smp)
        }
        samples = smoothed(dedup, window: 9)
        needsDisplay = true
    }

    private func smoothed(_ raw: [Sample], window: Int) -> [Sample] {
        guard raw.count > window else { return raw }
        let half = window / 2
        return raw.enumerated().map { i, s in
            let a = max(0, i - half), b = min(raw.count - 1, i + half)
            let n = Double(b - a + 1)
            let t = raw[a...b].reduce(0.0) { $0 + $1.temp } / n
            let rs = raw[a...b].compactMap { $0.rpm }
            let r: Double? = rs.isEmpty ? nil : rs.reduce(0, +) / Double(rs.count)
            let p = raw[a...b].reduce(0.0) { $0 + $1.w } / n
            return Sample(ts: s.ts, temp: t, rpm: r, w: p, mode: s.mode, pf: s.pf)
        }
    }

    static let tempColor = NSColor.systemOrange
    static let fanColor = NSColor.systemTeal
    static let powerColor = NSColor.systemPurple

    /// 底部模式色条：智能按性格深浅的蓝、手动橙、系统灰
    private func stripColor(_ s: Sample) -> NSColor {
        switch s.mode {
        case "manual":
            switch s.pf {
            case "quiet": return NSColor.systemBlue.withAlphaComponent(0.40)
            case "cool":  return NSColor.systemBlue
            default:      return NSColor.systemBlue.withAlphaComponent(0.70)
            }
        case "auto":   return NSColor.systemBlue.withAlphaComponent(0.25)
        case "custom": return .systemOrange
        case "waking", "degraded": return NSColor.systemYellow.withAlphaComponent(0.8)
        case "battery": return .systemGreen
        default:       return NSColor.systemGray.withAlphaComponent(0.6)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current else { return }
        ctx.saveGraphicsState()
        defer { ctx.restoreGraphicsState() }          // 所有出口都配对恢复

        let plot = NSRect(x: padL, y: padB, width: bounds.width - padL - padR,
                          height: bounds.height - padT - padB)
        guard plot.width > 20, plot.height > 20 else { return }
        let plotPath = NSBezierPath(roundedRect: plot, xRadius: 6, yRadius: 6)
        NSColor.labelColor.withAlphaComponent(isDark(self) ? 0.05 : 0.035).setFill()
        plotPath.fill()
        drawLegend()

        guard samples.count >= 2 else {
            let s = T("collecting")
            let f = NSFont.systemFont(ofSize: 11)
            let sz = (s as NSString).size(withAttributes: [.font: f])
            drawText(s, at: NSPoint(x: plot.midX - sz.width / 2, y: plot.midY - sz.height / 2),
                     size: 11, color: .secondaryLabelColor)
            return
        }

        let now = Date().timeIntervalSince1970
        let t0 = now - windowSec
        let temps = samples.map { $0.temp }
        var lo = floor((temps.min()! - 3) / 5) * 5
        var hi = ceil((temps.max()! + 3) / 5) * 5
        if let tg = targetTemp {                      // 目标温度线始终落在可视范围内
            lo = min(lo, floor((tg - 3) / 5) * 5)
            hi = max(hi, ceil((tg + 3) / 5) * 5)
        }
        lo = max(lo, 20); hi = min(hi, 110)
        if hi - lo < 15 { hi = min(110, lo + 15); lo = hi - 15 }   // 钳位后再保证跨度，防除零

        func px(_ ts: Double) -> CGFloat { plot.minX + CGFloat((ts - t0) / (now - t0)) * plot.width }
        func pyT(_ v: Double) -> CGFloat { plot.minY + CGFloat((v - lo) / (hi - lo)) * plot.height }
        func pyR(_ v: Double) -> CGFloat { plot.minY + CGFloat(v / rpmAxisMax) * plot.height }
        // 瓦特轴：模型就绪后产热/散热同轴直接比较（散热>产热即降温）
        let wMax: Double = {
            guard thermal != nil else { return 60 }
            let peak = samples.map { s in
                max(s.w, s.rpm.flatMap { dissipation(rpm: $0, temp: s.temp) } ?? 0) }.max() ?? 60
            return max(20, (peak / 10).rounded(.up) * 10)
        }()
        func pyWatt(_ v: Double) -> CGFloat { plot.minY + CGFloat(min(v, wMax) / wMax) * plot.height }
        func pyW(_ v: Double) -> CGFloat { pyR(min(fanMin + max(0, v - 8) * ffGain, rpmAxisMax)) }

        let axisColor = NSColor.tertiaryLabelColor
        let axisFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)
        func axisW(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: [.font: axisFont]).width }

        // 目标温度刻度先算好位置，左轴网格标签与它重叠时让位
        let targetY: CGFloat? = targetTemp.map { pyT($0) }

        // 网格线落在显示单位的整数刻度上（°F 每 20 度、°C 每 10 度），位置换算回摄氏
        let step: Double = useFahrenheit() ? 20 : 10
        var dv = (tDisp(lo) / step).rounded(.up) * step
        while dv <= tDisp(hi) {
            let c = useFahrenheit() ? (dv - 32) * 5 / 9 : dv
            let y = pyT(c)
            let g = NSBezierPath()
            g.lineWidth = 0.5
            g.move(to: NSPoint(x: plot.minX, y: y))
            g.line(to: NSPoint(x: plot.maxX, y: y))
            NSColor.labelColor.withAlphaComponent(0.08).setStroke()
            g.stroke()
            if targetY.map({ abs($0 - y) > 9 }) ?? true {
                let s = "\(Int(dv))°"
                drawText(s, at: NSPoint(x: plot.minX - 4 - axisW(s), y: y - 6), font: axisFont, color: axisColor)
            }
            dv += step
        }
        if let tg = targetTemp, let y = targetY {
            let s = "\(Int(tDisp(tg).rounded()))°"
            drawText(s, at: NSPoint(x: plot.minX - 4 - axisW(s), y: y - 6), font: axisFont,
                     color: NSColor.secondaryLabelColor)
        }
        if thermal != nil {
            for f in [0.0, 0.5, 1.0] {
                drawText(String(format: "%.0fW", wMax * f),
                         at: NSPoint(x: plot.maxX + 4, y: pyWatt(wMax * f) - 6), font: axisFont, color: axisColor)
            }
        } else {
            // 右轴刻度按 rpmAxisMax 动态生成：取能分成 ≤4 段的最小"整"步长
            let stepR = [500.0, 1000, 2000, 2500, 5000].first { rpmAxisMax / $0 <= 4 } ?? 5000
            var r = 0.0
            while r <= rpmAxisMax + 1 {
                let s = r == 0 ? "0" : (r.truncatingRemainder(dividingBy: 1000) == 0
                                        ? String(format: "%.0fk", r / 1000) : String(format: "%.1fk", r / 1000))
                drawText(s, at: NSPoint(x: plot.maxX + 4, y: pyR(r) - 6), font: axisFont, color: axisColor)
                r += stepR
            }
        }
        let wl = "-" + ChartWindowModel.shared.title, nl = T("now")
        drawText(wl, at: NSPoint(x: plot.minX, y: padB - 14), font: axisFont, color: axisColor)
        drawText(nl, at: NSPoint(x: plot.maxX - axisW(nl), y: padB - 14), font: axisFont, color: axisColor)

        // ---- 绘图区内（圆角裁剪） ----
        ctx.saveGraphicsState()
        plotPath.setClip()

        // 模式色条：底部 3pt；数据断口处留空
        var i = 0
        while i < samples.count {
            var j = i
            while j + 1 < samples.count && samples[j + 1].mode == samples[i].mode
                  && samples[j + 1].pf == samples[i].pf && samples[j + 1].ts - samples[j].ts <= 20 { j += 1 }
            // 与下一段相邻（无断口）时延伸到下一段起点，色条首尾相接
            let next = (j + 1 < samples.count && samples[j + 1].ts - samples[j].ts <= 20) ? j + 1 : j
            let x1 = px(samples[i].ts), x2 = max(px(samples[next].ts), x1 + 1)
            stripColor(samples[i]).setFill()
            NSRect(x: x1, y: plot.minY, width: x2 - x1, height: 3).fill()
            i = j + 1
        }

        // 目标温度：水平细虚线
        if let y = targetY {
            let tl = NSBezierPath()
            tl.lineWidth = 1
            tl.setLineDash([3, 3], count: 2, phase: 0)
            tl.move(to: NSPoint(x: plot.minX, y: y))
            tl.line(to: NSPoint(x: plot.maxX, y: y))
            NSColor.tertiaryLabelColor.setStroke()
            tl.stroke()
        }

        // 温度线下方渐变填充（0.25 → 0）
        let tempPts = samples.map { (px($0.ts), pyT($0.temp), $0.ts) }
        if let grad = NSGradient(starting: ChartView.tempColor.withAlphaComponent(0),
                                 ending: ChartView.tempColor.withAlphaComponent(0.25)) {
            for seg in runs(tempPts) {
                let p = splinePath(seg, lineWidth: 0)
                let endX = p.currentPoint.x
                p.line(to: NSPoint(x: endX, y: plot.minY))
                p.line(to: NSPoint(x: seg[0].x, y: plot.minY))
                p.close()
                grad.draw(in: p, angle: 90)
            }
        }

        if thermal != nil {
            // 产热（紫虚线）与散热（青实线）同为瓦特：青线在上 = 正在降温
            ChartView.powerColor.withAlphaComponent(0.9).setStroke()
            strokeSeries(samples.map { (px($0.ts), pyWatt($0.w), $0.ts) }, lineWidth: 1.0, dashed: true)
            ChartView.fanColor.setStroke()
            strokeSeries(samples.compactMap { s in
                s.rpm.flatMap { dissipation(rpm: $0, temp: s.temp) }
                     .map { (px(s.ts), pyWatt($0), s.ts) }
            }, lineWidth: 1.5)
        } else {
            if samples.contains(where: { $0.w > 0 }) {
                ChartView.powerColor.withAlphaComponent(0.9).setStroke()
                strokeSeries(samples.map { (px($0.ts), pyW($0.w), $0.ts) }, lineWidth: 1.0, dashed: true)
            }
            ChartView.fanColor.setStroke()
            strokeSeries(samples.compactMap { s in
                s.rpm.map { (px(s.ts), pyR($0), s.ts) } }, lineWidth: 1.5)
        }

        ChartView.tempColor.setStroke()
        strokeSeries(tempPts, lineWidth: 2)
        ctx.restoreGraphicsState()
    }

    /// 按采样间隔切分连续段：数据缺失处留断口，不用直线跨接假装连续
    private func runs(_ pts: [(x: CGFloat, y: CGFloat, ts: Double)]) -> [[NSPoint]] {
        var out: [[NSPoint]] = []
        var cur: [NSPoint] = []
        var lastTs: Double? = nil
        for p in pts {
            if let l = lastTs, p.ts - l > 20 {      // 超过 20 秒无样本视为断开
                if cur.count > 1 { out.append(cur) }
                cur = []
            }
            cur.append(NSPoint(x: p.x, y: p.y))
            lastTs = p.ts
        }
        if cur.count > 1 { out.append(cur) }
        return out
    }

    private func strokeSeries(_ pts: [(x: CGFloat, y: CGFloat, ts: Double)],
                              lineWidth: CGFloat, dashed: Bool = false) {
        for seg in runs(pts) {
            let p = splinePath(seg, lineWidth: lineWidth)
            if dashed { p.setLineDash([4, 3], count: 2, phase: 0) }
            p.stroke()
        }
    }

    /// 抽稀 + 向心参数化 Catmull-Rom 样条。
    /// 均匀参数化在数据剧变处（例如读数中断造成的近垂直跳变）会过冲并自交，
    /// 表现为曲线"向后回勾"；向心参数化（α=0.5）在数学上保证无尖点、无自交。
    private func splinePath(_ raw: [NSPoint], lineWidth: CGFloat) -> NSBezierPath {
        var pts = raw
        let maxPts = max(4, Int(bounds.width / 2.5))
        if pts.count > maxPts {
            let step = Double(pts.count) / Double(maxPts)
            pts = (0..<maxPts).map { raw[min(raw.count - 1, Int(Double($0) * step))] }
            if let last = raw.last, pts.last != last { pts.append(last) }
        }
        let path = NSBezierPath()
        path.lineWidth = lineWidth
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        guard pts.count > 2 else {
            if let f = pts.first {
                path.move(to: f)
                for p in pts.dropFirst() { path.line(to: p) }
            }
            return path
        }

        func dist(_ a: NSPoint, _ b: NSPoint) -> CGFloat {
            max(sqrt(pow(b.x - a.x, 2) + pow(b.y - a.y, 2)), 1e-4)
        }

        path.move(to: pts[0])
        for i in 0..<(pts.count - 1) {
            let p0 = i > 0 ? pts[i - 1] : pts[i]
            let p1 = pts[i], p2 = pts[i + 1]
            let p3 = i + 2 < pts.count ? pts[i + 2] : p2
            // 向心参数化：结点间距取欧氏距离的 0.5 次幂
            let d1 = pow(dist(p0, p1), 0.5)
            let d2 = pow(dist(p1, p2), 0.5)
            let d3 = pow(dist(p2, p3), 0.5)
            var c1 = NSPoint(x: p1.x + (p2.x - p1.x) / 3, y: p1.y + (p2.y - p1.y) / 3)
            var c2 = NSPoint(x: p2.x - (p2.x - p1.x) / 3, y: p2.y - (p2.y - p1.y) / 3)
            let k1 = 3 * d1 * (d1 + d2), k2 = 3 * d3 * (d3 + d2)
            if k1 > 1e-6 {
                c1 = NSPoint(
                    x: (d1 * d1 * p2.x - d2 * d2 * p0.x + (2 * d1 * d1 + 3 * d1 * d2 + d2 * d2) * p1.x) / k1,
                    y: (d1 * d1 * p2.y - d2 * d2 * p0.y + (2 * d1 * d1 + 3 * d1 * d2 + d2 * d2) * p1.y) / k1)
            }
            if k2 > 1e-6 {
                c2 = NSPoint(
                    x: (d3 * d3 * p1.x - d2 * d2 * p3.x + (2 * d3 * d3 + 3 * d3 * d2 + d2 * d2) * p2.x) / k2,
                    y: (d3 * d3 * p1.y - d2 * d2 * p3.y + (2 * d3 * d3 + 3 * d3 * d2 + d2 * d2) * p2.y) / k2)
            }
            // 兜底：控制点的 x 必须落在区段内，杜绝任何情况下的时间轴回退
            c1.x = min(max(c1.x, p1.x), p2.x)
            c2.x = min(max(c2.x, p1.x), p2.x)
            path.curve(to: p2, controlPoint1: c1, controlPoint2: c2)
        }
        return path
    }

    /// 图例一行：温度 / 转速(散热) / 功耗(产热)
    private func drawLegend() {
        let f = NSFont.systemFont(ofSize: 10)
        func w(_ t: String) -> CGFloat { (t as NSString).size(withAttributes: [.font: f]).width }
        let lines: [(NSColor, String, Bool, CGFloat)] = [
            (ChartView.tempColor, T("lgTemp"), false, 2),
            (ChartView.fanColor, thermal != nil ? T("lgCooling") : T("lgRpm"), false, 1.5),
            (ChartView.powerColor.withAlphaComponent(0.9), thermal != nil ? T("lgHeat") : T("lgPower"), true, 1.2),
        ]
        var x = padL
        for (c, name, dashed, lw) in lines {
            c.setStroke()
            let seg = NSBezierPath()
            seg.lineWidth = lw
            seg.lineCapStyle = .round
            if dashed { seg.setLineDash([3, 2.5], count: 2, phase: 0) }
            seg.move(to: NSPoint(x: x, y: 7.5)); seg.line(to: NSPoint(x: x + 12, y: 7.5))
            seg.stroke()
            drawText(name, at: NSPoint(x: x + 16, y: 1), font: f, color: .secondaryLabelColor)
            x += 16 + w(name) + 14
        }
    }

    private func drawText(_ s: String, at p: NSPoint, size: CGFloat, color: NSColor) {
        drawText(s, at: p, font: .systemFont(ofSize: size), color: color)
    }
    private func drawText(_ s: String, at p: NSPoint, font: NSFont, color: NSColor) {
        (s as NSString).draw(at: p, withAttributes: [.font: font, .foregroundColor: color])
    }
}

/// 图表区块：标题行（左标题、右时间窗）+ 图表。菜单与面板共用。
func chartSection(_ chart: ChartView, height: CGFloat, titleSize: CGFloat,
                  segSize: NSControl.ControlSize) -> NSStackView {
    let title = makeLabel(T("chartTitle"), size: titleSize, weight: .semibold,
                          color: titleSize < 12 ? .secondaryLabelColor : .labelColor)
    title.setContentHuggingPriority(.init(1), for: .horizontal)
    title.setContentCompressionResistancePriority(.init(250), for: .horizontal)
    let seg = ChartWindowModel.shared.makeControl(size: segSize)
    let head = hStack([title, seg], spacing: 8)
    chart.translatesAutoresizingMaskIntoConstraints = false
    chart.heightAnchor.constraint(equalToConstant: height).isActive = true
    let s = vStack([head, chart], spacing: 6)
    pinWidth(head, to: s)
    pinWidth(chart, to: s)
    return s
}

// MARK: - 转速控件

final class SpeedControlView: NSView {
    var actual: Double? = nil          // nil = 实际转速未知（电池/系统暂管/停转）：不画实心点

    var setpoint: Double?
    var isEnabled = true { didSet { if isEnabled != oldValue { needsDisplay = true } } }
    var dragging = false
    var onPick: ((Int) -> Void)?
    var onDrag: ((Int) -> Void)?

    private let inset: CGFloat = 9

    private var lowEnd: Double { lowRangeOn ? 0 : fanMin }
    private var trackY: CGFloat { bounds.maxY - 10 }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 32) }

    private func xFor(_ rpm: Double) -> CGFloat {
        let lo = lowEnd
        return inset + CGFloat((min(max(rpm, lo), fanMax) - lo) / max(1, fanMax - lo)) * (bounds.width - inset * 2)
    }
    private func rpmFor(_ x: CGFloat) -> Double {
        let lo = lowEnd
        let f = Double((x - inset) / (bounds.width - inset * 2))
        var v = lo + min(max(f, 0), 1) * (fanMax - lo)
        if lowRangeOn && v < spinFloor {          // 死区：只能停转或起转门限，不能停在中间
            v = v < spinFloor * 0.6 ? 0 : spinFloor
        }
        return v
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        if !isEnabled { cg.setAlpha(0.35); cg.beginTransparencyLayer(auxiliaryInfo: nil) }
        defer { if !isEnabled { cg.endTransparencyLayer() } }

        let y = trackY
        let x0 = inset, x1 = bounds.width - inset
        let track = NSRect(x: x0, y: y - 2, width: x1 - x0, height: 4)
        NSColor.labelColor.withAlphaComponent(isDark(self) ? 0.18 : 0.12).setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()

        if let a = actual {
            ChartView.fanColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: x0, y: y - 2, width: max(4, xFor(a) - x0), height: 4),
                         xRadius: 2, yRadius: 2).fill()
        }

        // 低转区死区（0~spinFloor）：斜纹，表示不可驻留
        if lowRangeOn && spinFloor > 0 {
            let dz = NSRect(x: x0, y: y - 2, width: xFor(spinFloor) - x0, height: 4)
            NSGraphicsContext.current?.saveGraphicsState()
            NSBezierPath(roundedRect: dz, xRadius: 2, yRadius: 2).setClip()
            NSColor.windowBackgroundColor.withAlphaComponent(0.55).setFill()
            dz.fill()
            let hatch = NSBezierPath()
            hatch.lineWidth = 1
            var hx = dz.minX - 6
            while hx < dz.maxX + 6 {
                hatch.move(to: NSPoint(x: hx, y: dz.minY))
                hatch.line(to: NSPoint(x: hx + 4, y: dz.maxY))
                hx += 3
            }
            NSColor.secondaryLabelColor.withAlphaComponent(0.5).setStroke()
            hatch.stroke()
            NSGraphicsContext.current?.restoreGraphicsState()
        }

        if let sp = setpoint {            // 手动目标：空心橙环
            let x = xFor(sp)
            let ring = NSBezierPath(ovalIn: NSRect(x: x - 7, y: y - 7, width: 14, height: 14))
            ring.lineWidth = 2
            NSColor.systemOrange.setStroke()
            ring.stroke()
        }

        // 实际转速：实心圆点 + 白描边 + 细阴影
        if let a = actual {
            let ax = xFor(a)
            NSGraphicsContext.current?.saveGraphicsState()
            let sh = NSShadow()
            sh.shadowColor = NSColor.black.withAlphaComponent(0.3)
            sh.shadowBlurRadius = 2
            sh.shadowOffset = NSSize(width: 0, height: -0.5)
            sh.set()
            let knob = NSBezierPath(ovalIn: NSRect(x: ax - 6, y: y - 6, width: 12, height: 12))
            ChartView.fanColor.setFill()
            knob.fill()
            NSGraphicsContext.current?.restoreGraphicsState()
            knob.lineWidth = 1.5
            NSColor.white.setStroke()
            knob.stroke()
        }

        // 两端刻度
        let f = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: NSColor.tertiaryLabelColor]
        let lo = "\(Int(lowEnd))", hi = "\(Int(fanMax))"
        (lo as NSString).draw(at: NSPoint(x: x0 - 2, y: 0), withAttributes: attrs)
        let hw = (hi as NSString).size(withAttributes: attrs).width
        (hi as NSString).draw(at: NSPoint(x: x1 - hw + 2, y: 0), withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) { handle(event, final: false) }
    override func mouseDragged(with event: NSEvent) { handle(event, final: false) }
    override func mouseUp(with event: NSEvent) { handle(event, final: true) }

    private func handle(_ event: NSEvent, final: Bool) {
        guard isEnabled else { return }
        let p = convert(event.locationInWindow, from: nil)
        let rpm = rpmFor(p.x)
        dragging = !final
        setpoint = rpm
        needsDisplay = true
        if final { onPick?(Int(rpm)) } else { onDrag?(Int(rpm)) }
    }
}

/// 转速数值文案：手动且实际与目标相差较大时显示 "实际 → 目标"
func speedText(_ st: FanStatus?) -> String {
    guard let st, !st.stale else { return T("noData") }
    if let a = st.act, st.mode == "custom", let r = st.rpm, abs(a - r) > 150 {
        return "\(Int(a)) → \(Int(r)) RPM"
    }
    return st.act.map { "\(Int($0)) RPM" } ?? T("noData")
}

func makeModeSeg(size: NSControl.ControlSize, target: AnyObject, action: Selector) -> NSSegmentedControl {
    let s = NSSegmentedControl(labels: [T("segSmart"), T("segManual"), T("segSystem")],
                               trackingMode: .selectOne, target: target, action: action)
    s.controlSize = size
    s.segmentDistribution = .fillEqually
    s.translatesAutoresizingMaskIntoConstraints = false
    return s
}

func makeProfileSeg(size: NSControl.ControlSize, target: AnyObject, action: Selector) -> NSSegmentedControl {
    let s = NSSegmentedControl(labels: [T("pQuiet"), T("pBalanced"), T("pCool")],
                               trackingMode: .selectOne, target: target, action: action)
    s.controlSize = size
    s.segmentDistribution = .fillEqually
    s.translatesAutoresizingMaskIntoConstraints = false
    return s
}

let profileCodes = ["quiet", "balanced", "cool"]

// MARK: - 菜单内容（自定义 view 的菜单项；快照模式也复用）

/// 菜单项宿主：固定宽度，高度按内容 fittingSize 计算
final class MenuHostView: NSView {
    let content: NSView
    let insets: NSEdgeInsets

    init(width: CGFloat, content: NSView, insets: NSEdgeInsets) {
        self.content = content
        self.insets = insets
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left),
            content.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            content.widthAnchor.constraint(equalToConstant: width - insets.left - insets.right),
        ])
        fit()
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    @discardableResult
    func fit() -> Bool {
        let h = ceil(content.fittingSize.height) + insets.top + insets.bottom
        guard abs(frame.height - h) > 0.5 else { return false }
        setFrameSize(NSSize(width: frame.width, height: h))
        return true
    }
}

final class MenuContent: NSObject {
    static let width: CGFloat = 320
    weak var app: AppDelegate?

    let tempLabel = makeLabel("--", size: 30, weight: .semibold, mono: true)
    let pill = StatusPill()
    let fanStat = StatBlock(T("statFan"), titleSize: 10, valueSize: 13, align: .trailing)
    let powerStat = StatBlock(T("statPower"), titleSize: 10, valueSize: 13, align: .trailing)
    let chart = ChartView(frame: .zero)
    let speed = SpeedControlView(frame: .zero)
    let speedValue = makeLabel(T("noData"), size: 12, weight: .medium, mono: true)
    var modeSeg: NSSegmentedControl!
    var profileSeg: NSSegmentedControl!
    var bannerViews: [BannerView] = []

    var headerHost: MenuHostView!
    var bannerHosts: [MenuHostView] = []
    var chartHost: MenuHostView!
    var speedHost: MenuHostView!
    var modeHost: MenuHostView!

    static let bannerSlots = 4

    init(app: AppDelegate) {
        self.app = app
        super.init()
        let w = MenuContent.width
        let side: CGFloat = 14

        // 1. 仪表头部
        pill.maxWidth = 190
        let left = vStack([tempLabel, pill], spacing: 5)
        let right = vStack([fanStat, powerStat], spacing: 6, align: .trailing)
        right.setContentHuggingPriority(.required, for: .horizontal)
        let header = hStack([left, flexSpacer(), right], spacing: 8, align: .centerY)
        headerHost = MenuHostView(width: w, content: header,
                                  insets: NSEdgeInsets(top: 8, left: side, bottom: 8, right: side))

        // 2. 警示横幅（预留固定槽位，按需显隐）
        for _ in 0..<MenuContent.bannerSlots {
            let b = BannerView(width: w - 2 * 10, fontSize: 11.5)
            b.onClick = { [weak self] a in self?.app?.performAlert(a) }
            bannerViews.append(b)
            bannerHosts.append(MenuHostView(width: w, content: b,
                                            insets: NSEdgeInsets(top: 3, left: 10, bottom: 3, right: 10)))
        }

        // 3. 图表
        chartHost = MenuHostView(width: w, content: chartSection(chart, height: 150, titleSize: 11, segSize: .mini),
                                 insets: NSEdgeInsets(top: 6, left: side, bottom: 4, right: side))

        // 4. 转速滑杆
        let speedTitle = makeLabel(T("fanSpeed"), size: 11, weight: .semibold, color: .secondaryLabelColor)
        speedTitle.setContentHuggingPriority(.init(1), for: .horizontal)
        speedValue.alignment = .right
        speedValue.setContentHuggingPriority(.required, for: .horizontal)
        let speedHead = hStack([speedTitle, speedValue])
        let speedBox = vStack([speedHead, speed], spacing: 4)
        pinWidth(speedHead, to: speedBox)
        pinWidth(speed, to: speedBox)
        speedHost = MenuHostView(width: w, content: speedBox,
                                 insets: NSEdgeInsets(top: 6, left: side, bottom: 4, right: side))
        speed.onDrag = { [weak self] rpm in
            self?.speedValue.stringValue = "\(rpm) RPM · \(T("releaseApply"))"
        }
        speed.onPick = { [weak self] rpm in
            self?.speedValue.stringValue = "\(rpm) RPM"
            self?.app?.pickSpeed(rpm)
        }

        // 5. 模式分段 + 性格分段
        modeSeg = makeModeSeg(size: .regular, target: self, action: #selector(modeClicked(_:)))
        profileSeg = makeProfileSeg(size: .small, target: self, action: #selector(profileClicked(_:)))
        let modeBox = vStack([modeSeg, profileSeg], spacing: 7)
        pinWidth(modeSeg, to: modeBox)
        pinWidth(profileSeg, to: modeBox)
        modeHost = MenuHostView(width: w, content: modeBox,
                                insets: NSEdgeInsets(top: 6, left: side, bottom: 6, right: side))
    }

    @objc func modeClicked(_ s: NSSegmentedControl) { app?.pickMode(s.selectedSegment) }
    @objc func profileClicked(_ s: NSSegmentedControl) {
        guard s.selectedSegment >= 0 else { return }
        app?.pickProfile(profileCodes[s.selectedSegment])
    }

    private var lastTempKey = ""

    /// 返回横幅布局是否变化
    @discardableResult
    func update(_ st: FanStatus?, alerts: [UIAlert], shownMode: Int, shownProfile: String) -> Bool {
        let tk = "\(st?.temp ?? -1)|\(tUnit())"
        if tk != lastTempKey { lastTempKey = tk; tempLabel.attributedStringValue = tempAttr(st?.stale == false ? st?.temp : nil, big: 30, small: 15) }
        let (c, t, short) = statusPill(st)
        pill.set(c, t, short: short)
        fanStat.setText(st.flatMap { $0.stale ? nil : $0.act }.map { "\(Int($0)) RPM" } ?? T("noData"))
        powerStat.setPower(st?.stale == false ? st?.power : nil, charge: st?.stale == false ? st?.chargeW : nil)

        var changed = false
        for (i, b) in bannerViews.enumerated() where b.configure(i < alerts.count ? alerts[i] : nil) {
            changed = true
            bannerHosts[i].fit()
        }

        let ok = st?.controllable ?? false
        if !speed.dragging {
            speed.actual = st?.stale == false ? st?.act : nil
            speed.setpoint = (st?.mode == "custom") ? st?.rpm : nil
            speed.isEnabled = ok
            speed.needsDisplay = true
            speedValue.setStringIfChanged(speedText(st))
        }
        modeSeg.isEnabled = ok
        if modeSeg.selectedSegment != shownMode { modeSeg.selectedSegment = shownMode }
        profileSeg.isEnabled = ok && shownMode == 0
        let pi = profileCodes.firstIndex(of: shownProfile) ?? 1
        if profileSeg.selectedSegment != pi { profileSeg.selectedSegment = pi }
        return changed
    }
}

// MARK: - 控制面板窗口

final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// 面板文档视图；快照模式下自己画窗口底色（NSVisualEffectView 渲染不进 cacheDisplay）
final class PanelDocView: NSView {
    var paintsBackground = false
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        if paintsBackground { NSColor.windowBackgroundColor.setFill(); bounds.fill() }
    }
}

final class PanelController: NSObject, NSWindowDelegate {
    static let width: CGFloat = 440
    static let pad: CGFloat = 20
    static var inner: CGFloat { width - 2 * pad - 2 * CardView.pad }   // 卡片内容宽 372

    weak var app: AppDelegate?
    let window: NSWindow
    let doc = PanelDocView()
    let stack = NSStackView()

    let tempBig = makeLabel("--", size: 44, weight: .semibold, mono: true)
    let pill = StatusPill()
    let fanStat = StatBlock(T("statFanSpeed"), titleSize: 11, valueSize: 15, align: .leading)
    let powerStat = StatBlock(T("sysPower"), titleSize: 11, valueSize: 15, align: .leading)
    let targetStat = StatBlock(T("targetTemp"), titleSize: 11, valueSize: 15, align: .leading)
    var banners: [BannerView] = []
    let chart = ChartView(frame: .zero)
    var modeSeg: NSSegmentedControl!
    var profileSeg: NSSegmentedControl!
    let speed = SpeedControlView(frame: .zero)
    let speedValue = makeLabel(T("noData"), size: 13, weight: .medium, mono: true)
    var maxBtn: NSButton!
    let lowBox = NSButton(checkboxWithTitle: T("lowRange"), target: nil, action: nil)
    let loginSw = NSSwitch()
    let iconSw = NSSwitch()
    let powerSw = NSSwitch()
    let keepSw = NSSwitch()
    var unitSeg: NSSegmentedControl!
    var langPop: NSPopUpButton!
    let footerVer = makeLabel("", size: 11, color: .tertiaryLabelColor)
    var timer: Timer?

    init(app: AppDelegate, snapshot: Bool = false) {
        self.app = app
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: PanelController.width, height: 720),
                          styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Fanctl"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self

        let fx = NSVisualEffectView()
        fx.material = .windowBackground
        fx.blendingMode = .behindWindow
        fx.state = .followsWindowActiveState
        window.contentView = fx

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        fx.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: fx.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: fx.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: fx.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: fx.bottomAnchor),
        ])
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.paintsBackground = snapshot
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.widthAnchor.constraint(equalToConstant: PanelController.width),
        ])

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        // 透明标题栏下内容延伸到顶：顶部额外让出标题栏高度（快照没有标题栏）
        let titlebarH = snapshot ? 0 : max(0, window.frame.height - window.contentLayoutRect.height)
        let p = PanelController.pad
        stack.edgeInsets = NSEdgeInsets(top: p + titlebarH, left: p, bottom: p, right: p)
        doc.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])

        let blocks: [NSView] = [statusCard()] + makeBanners() + [chartCard(), fanCard(), settingsCard(), footer()]
        for b in blocks {
            stack.addArrangedSubview(b)
            pinWidth(b, to: stack, inset: 2 * p)
        }
        stack.setCustomSpacing(8, after: blocks[0])
        for b in banners { stack.setCustomSpacing(8, after: b) }
        fitWindow()
        window.center()
    }

    // MARK: 卡片

    private func cardTitle(_ s: String) -> NSTextField {
        makeLabel(s, size: 13, weight: .semibold)
    }

    private func statusCard() -> NSView {
        let caption = makeLabel(T("cpuTemp"), size: 11, color: .secondaryLabelColor)
        let tempCol = vStack([tempBig, caption], spacing: 0)
        pill.maxWidth = 260
        let pillCol = vStack([pill], spacing: 0, align: .trailing)
        let top = hStack([tempCol, flexSpacer(), pillCol], spacing: 10, align: .top)
        let stats = NSStackView(views: [fanStat, powerStat, targetStat])
        stats.orientation = .horizontal
        stats.distribution = .fillEqually
        stats.spacing = 10
        stats.translatesAutoresizingMaskIntoConstraints = false
        return CardView([top, HairlineView(), stats], spacing: 12)
    }

    private func makeBanners() -> [NSView] {
        banners = (0..<MenuContent.bannerSlots).map { _ in
            let b = BannerView(width: PanelController.width - 2 * PanelController.pad, fontSize: 12)
            b.onClick = { [weak self] a in self?.app?.performAlert(a) }
            return b
        }
        return banners
    }

    private func chartCard() -> NSView {
        CardView([chartSection(chart, height: 190, titleSize: 13, segSize: .small)], spacing: 0)
    }

    private func fanCard() -> NSView {
        let inner = PanelController.inner
        maxBtn = NSButton(title: T("maxSpeed"), target: self, action: #selector(maxClicked))
        maxBtn.bezelStyle = .rounded
        maxBtn.controlSize = .small
        maxBtn.font = .systemFont(ofSize: 11)
        maxBtn.image = sfSymbol("wind", size: 11)
        maxBtn.imagePosition = .imageLeading
        maxBtn.setContentHuggingPriority(.required, for: .horizontal)
        let title = cardTitle(T("fanControl"))
        title.setContentHuggingPriority(.init(1), for: .horizontal)
        let head = hStack([title, maxBtn])

        modeSeg = makeModeSeg(size: .large, target: self, action: #selector(modeClicked(_:)))
        profileSeg = makeProfileSeg(size: .regular, target: self, action: #selector(profileClicked(_:)))
        profileSeg.widthAnchor.constraint(equalToConstant: 230).isActive = true
        let profLabel = makeLabel(T("profile"), size: 13)
        profLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        let profRow = hStack([profLabel, profileSeg], spacing: 12)

        speedValue.alignment = .right
        speedValue.setContentHuggingPriority(.required, for: .horizontal)
        speedValue.widthAnchor.constraint(greaterThanOrEqualToConstant: 92).isActive = true
        speed.setContentHuggingPriority(.init(1), for: .horizontal)
        let speedRow = hStack([speed, speedValue], spacing: 10, align: .top)
        speed.onDrag = { [weak self] rpm in self?.speedValue.stringValue = "\(rpm) RPM" }
        speed.onPick = { [weak self] rpm in
            self?.speedValue.stringValue = "\(rpm) RPM"
            self?.app?.pickSpeed(rpm)
        }

        lowBox.target = self
        lowBox.action = #selector(toggleLowRange)
        lowBox.font = .systemFont(ofSize: 13)
        let lowHint = makeWrapLabel(T("lowRangeHint"), size: 11, color: .secondaryLabelColor, width: inner - 20)
        let lowHintRow = hStack([spacerFixed(20), lowHint], spacing: 0, align: .top)
        let lowBlock = vStack([lowBox, lowHintRow], spacing: 3)

        let card = CardView([head, modeSeg, profRow, speedRow, HairlineView(), lowBlock], spacing: 12)
        return card
    }

    private func spacerFixed(_ w: CGFloat) -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: w).isActive = true
        return v
    }

    /// 表单行：左标签 + 右控件（标签过长时换行，不压控件）
    private func formRow(_ title: String, _ control: NSView, controlWidth: CGFloat, hint: String? = nil) -> NSView {
        let inner = PanelController.inner
        let label = makeWrapLabel(title, size: 13, color: .labelColor, width: inner - controlWidth - 12)
        label.setContentHuggingPriority(.init(1), for: .horizontal)
        label.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = hStack([label, control], spacing: 12)
        guard let hint else { return row }
        let h = makeWrapLabel(hint, size: 11, color: .secondaryLabelColor, width: inner)
        let v = vStack([row, h], spacing: 4)
        pinWidth(row, to: v)
        return v
    }

    private func settingsCard() -> NSView {
        for (sw, sel) in [(loginSw, #selector(toggleLogin)), (iconSw, #selector(toggleIcon)),
                          (powerSw, #selector(togglePower)), (keepSw, #selector(toggleKeep))] {
            sw.controlSize = .small
            sw.target = self
            sw.action = sel
        }
        unitSeg = NSSegmentedControl(labels: [T("unitAuto"), "°C", "°F"], trackingMode: .selectOne,
                                     target: self, action: #selector(pickUnit(_:)))
        unitSeg.segmentDistribution = .fillEqually
        unitSeg.widthAnchor.constraint(equalToConstant: 190).isActive = true
        unitSeg.selectedSegment = ["auto", "c", "f"].firstIndex(
            of: UserDefaults.standard.string(forKey: tempUnitKey) ?? "auto") ?? 0

        langPop = NSPopUpButton(frame: .zero, pullsDown: false)
        let current = UserDefaults.standard.string(forKey: langOverrideKey)
        for (code, name) in langChoices {
            langPop.addItem(withTitle: code == nil ? T("langSystem") : name)
            langPop.lastItem?.representedObject = code as Any?
            if code == current { langPop.select(langPop.lastItem) }
        }
        langPop.target = self
        langPop.action = #selector(pickLangPopup(_:))
        langPop.widthAnchor.constraint(equalToConstant: 190).isActive = true

        let swW: CGFloat = 40
        let rows: [NSView] = [
            formRow(T("loginStart"), loginSw, controlWidth: swW),
            formRow(T("showIcon"), iconSw, controlWidth: swW, hint: T("hint")),
            formRow(T("showPower"), powerSw, controlWidth: swW),
            formRow(T("keepRunning"), keepSw, controlWidth: swW, hint: T("keepRunningHint")),
            formRow(T("tempUnit"), unitSeg, controlWidth: 190),
            formRow(T("language"), langPop, controlWidth: 190),
        ]
        var views: [NSView] = [cardTitle(T("settings"))]
        for (i, r) in rows.enumerated() {
            if i > 0 { views.append(HairlineView()) }
            views.append(r)
        }
        return CardView(views, spacing: 10)
    }

    private func linkButton(_ title: String, _ sel: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: sel)
        b.isBordered = false
        b.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.linkColor])
        b.translatesAutoresizingMaskIntoConstraints = false
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        return b
    }

    private func footer() -> NSView {
        footerVer.setContentHuggingPriority(.init(1), for: .horizontal)
        footerVer.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        let links = [linkButton(T("checkUpdateShort"), #selector(checkUpd)),
                     linkButton(T("feedbackShort"), #selector(openMail)),
                     linkButton(T("website"), #selector(openSite))]
        return hStack([footerVer] + links, spacing: 12)
    }

    // MARK: 窗口

    /// 窗口高度贴合内容；超过屏幕高度时由滚动视图承接
    func fitWindow() {
        doc.layoutSubtreeIfNeeded()
        let h = ceil(stack.fittingSize.height)
        let maxH = ((window.screen ?? NSScreen.main)?.visibleFrame.height ?? 900) - 20
        let newH = min(h, maxH)
        var f = window.frame
        guard abs(f.height - newH) > 1 else { return }
        f.origin.y += f.height - newH
        f.size.height = newH
        window.setFrame(f, display: window.isVisible)
    }

    func show() {
        syncChecks()
        refresh()
        chart.reload(force: true)   // 窗口即将显示，同 menuWillOpen
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        timer?.invalidate()
        timer = nil
        timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.window.isVisible,
                  self.window.occlusionState.contains(.visible) else { return }
            self.refresh()
            self.chart.reload()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
    }

    func syncChecks() {
        loginSw.state = FileManager.default.fileExists(atPath: AppDelegate.agentPlistPath) ? .on : .off
        iconSw.state = AppDelegate.menuIconShown() ? .on : .off
        powerSw.state = AppDelegate.showPowerInBar() ? .on : .off
        keepSw.state = UserDefaults.standard.bool(forKey: keepRunningKey) ? .on : .off
        lowBox.state = lowRangeOn ? .on : .off
    }

    // MARK: 动作

    @objc func modeClicked(_ s: NSSegmentedControl) { app?.pickMode(s.selectedSegment) }
    @objc func profileClicked(_ s: NSSegmentedControl) {
        guard s.selectedSegment >= 0 else { return }
        app?.pickProfile(profileCodes[s.selectedSegment])
    }
    @objc func maxClicked() { app?.cmdMax() }

    @objc func toggleLogin() { AppDelegate.setLaunchAtLogin(loginSw.state == .on) }

    @objc func toggleLowRange() {
        app?.writeCmd(lowBox.state == .on ? "lowrange on" : "lowrange off")
    }

    @objc func toggleIcon() {
        UserDefaults.standard.set(iconSw.state == .on, forKey: "showMenuIcon")
        app?.applyMenuIconVisibility()
    }

    @objc func togglePower() {
        UserDefaults.standard.set(powerSw.state == .on, forKey: "showPowerInBar")
        app?.lastBar = nil      // 强制下轮重绘
        app?.refresh()
    }

    @objc func toggleKeep() {
        UserDefaults.standard.set(keepSw.state == .on, forKey: keepRunningKey)
        app?.updateQuitTitles()
    }

    @objc func pickUnit(_ sender: NSSegmentedControl) {
        UserDefaults.standard.set(["auto", "c", "f"][sender.selectedSegment], forKey: tempUnitKey)
        app?.lastBar = nil            // 强制刷新菜单栏文本
        app?.refresh()
        refresh()
        chart.forceRedraw()
        app?.menu?.chart.forceRedraw()
    }

    @objc func pickLangPopup(_ sender: NSPopUpButton) {
        app?.applyLanguage(sender.selectedItem?.representedObject as? String)
    }

    @objc func checkUpd() { app?.checkUpdates(interactive: true) }

    @objc func openMail() {
        NSWorkspace.shared.open(URL(string: "mailto:\(feedbackEmail)?subject=Fanctl%20Feedback")!)
    }

    @objc func openSite() {
        NSWorkspace.shared.open(URL(string: websiteURL)!)
    }

    // MARK: 刷新

    func refresh() {
        let st = readStatus()
        update(st, alerts: app?.computeAlerts(st) ?? [])
    }

    private var lastTempKey = ""

    func update(_ st: FanStatus?, alerts: [UIAlert]) {
        let live = st.map { !$0.stale } ?? false
        let tk = "\(live ? st?.temp ?? -1 : -1)|\(tUnit())"
        if tk != lastTempKey { lastTempKey = tk; tempBig.attributedStringValue = tempAttr(live ? st?.temp : nil, big: 44, small: 20) }
        let (c, t, short) = statusPill(st)
        pill.set(c, t, short: short)
        fanStat.setText(live ? (st?.act.map { "\(Int($0)) RPM" } ?? T("noData")) : T("noData"))
        powerStat.setPower(live ? st?.power : nil, charge: live ? st?.chargeW : nil)
        targetStat.setText(st?.target.map { tFmt($0, 0) } ?? T("noData"))

        var changed = false
        for (i, b) in banners.enumerated() where b.configure(i < alerts.count ? alerts[i] : nil) { changed = true }

        let ok = st?.controllable ?? false
        let shown = app?.shownMode(st) ?? modeSegIndex(st)
        modeSeg.isEnabled = ok
        if modeSeg.selectedSegment != shown { modeSeg.selectedSegment = shown }
        profileSeg.isEnabled = ok && shown == 0
        let pi = profileCodes.firstIndex(of: app?.shownProfile(st) ?? st?.profile ?? "balanced") ?? 1
        if profileSeg.selectedSegment != pi { profileSeg.selectedSegment = pi }
        maxBtn.isEnabled = ok
        if !speed.dragging {
            speed.actual = st?.stale == false ? st?.act : nil
            speed.setpoint = (st?.mode == "custom") ? st?.rpm : nil
            speed.isEnabled = ok
            speed.needsDisplay = true
            speedValue.setStringIfChanged(speedText(st))
        }
        lowBox.isEnabled = st != nil
        if st != nil { lowBox.state = lowRangeOn ? .on : .off }
        let svc = st.map { $0.ver.map { "v" + $0 } ?? T("verLegacy") } ?? T("noData")
        footerVer.setStringIfChanged("Fanctl v\(appVersion) · \(T("svcLabel")) \(svc)")
        if changed { fitWindow() }
    }
}

// MARK: - 更新器（GitHub Releases 原生，无第三方依赖）

enum Updater {
    static let api = "https://api.github.com/repos/TomEageer/fanctl/releases/latest"
    static let assetURL = "https://github.com/TomEageer/fanctl/releases/latest/download/Fanctl.zip"

    static func fetchLatest(_ done: @escaping (String?) -> Void) {
        guard let url = URL(string: api) else { done(nil); return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        URLSession.shared.dataTask(with: req) { data, _, _ in
            var tag: String?
            if let d = data,
               let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let t = j["tag_name"] as? String {
                tag = t.hasPrefix("v") ? String(t.dropFirst()) : t
            }
            DispatchQueue.main.async { done(tag) }
        }.resume()
    }

    static func isNewer(_ remote: String, than local: String) -> Bool {
        let r = remote.split(separator: ".").map { Int($0) ?? 0 }
        let l = local.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(r.count, l.count) {
            let a = i < r.count ? r[i] : 0
            let b = i < l.count ? l[i] : 0
            if a != b { return a > b }
        }
        return false
    }

}

// MARK: - 更新进度窗口（下载百分比 → 解压 → 授权 → 重启）

final class UpdateProgressController: NSObject, URLSessionDownloadDelegate {
    static var active: UpdateProgressController?      // 保活 + 防重入
    private var session: URLSession?
    private var cancelled = false
    private let window: NSWindow
    private let bar = NSProgressIndicator(frame: NSRect(x: 20, y: 34, width: 280, height: 16))
    private let label = NSTextField(labelWithString: "…")
    private let onFail: () -> Void
    private let tmp = NSTemporaryDirectory() + "fanctl-update"

    init(onFail: @escaping () -> Void) {
        self.onFail = onFail
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 92),
                          styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        window.title = "Fanctl"
        window.level = .floating
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 92))
        label.frame = NSRect(x: 20, y: 58, width: 280, height: 18)
        label.font = .systemFont(ofSize: 12)
        bar.minValue = 0
        bar.maxValue = 100
        bar.isIndeterminate = false
        let cancel = NSButton(title: T("cancel"), target: self, action: #selector(cancelUpdate))
        cancel.bezelStyle = .rounded
        cancel.frame = NSRect(x: 228, y: 2, width: 76, height: 28)
        root.addSubview(cancel)
        root.addSubview(label)
        root.addSubview(bar)
        window.contentView = root
        window.center()
    }

    func start() {
        guard UpdateProgressController.active == nil else { return }
        UpdateProgressController.active = self
        label.stringValue = T("updDownloading") + " 0%"
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try? FileManager.default.removeItem(atPath: tmp)
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        let s = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        session = s
        s.downloadTask(with: URL(string: Updater.assetURL)!).resume()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite total: Int64) {
        guard total > 0 else { return }
        let pct = Double(totalBytesWritten) / Double(total) * 100
        DispatchQueue.main.async {
            self.bar.doubleValue = pct
            self.label.stringValue = T("updDownloading") + String(format: " %.0f%%", pct)
        }
    }

    @objc func cancelUpdate() {
        cancelled = true
        session?.invalidateAndCancel()
        session = nil
        window.orderOut(nil)
        UpdateProgressController.active = nil
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if cancelled { return }
        let zip = tmp + "/Fanctl.zip"
        try? FileManager.default.moveItem(at: location, to: URL(fileURLWithPath: zip))
        DispatchQueue.main.async {
            self.bar.isIndeterminate = true
            self.bar.startAnimation(nil)
            self.label.stringValue = T("updExtract")
        }
        let un = Process()
        un.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        un.arguments = ["-x", "-k", zip, tmp]
        try? un.run()
        un.waitUntilExit()
        let ok = un.terminationStatus == 0 && FileManager.default.fileExists(atPath: tmp + "/Fanctl.app")
        DispatchQueue.main.async {
            guard ok else { self.finish(failed: true); return }
            self.label.stringValue = T("updAuth")
            let priv = "rm -rf /Applications/Fanctl.app && cp -R '\(self.tmp)/Fanctl.app' /Applications/ && /bin/bash '/Applications/Fanctl.app/Contents/Resources/install-helper.sh' '/Applications/Fanctl.app/Contents/Resources' && rm -rf '\(self.tmp)'"
            let osa = "do shell script \"\(priv.replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
            var err: NSDictionary?
            NSAppleScript(source: osa)?.executeAndReturnError(&err)
            if let err {
                self.finish(failed: (err["NSAppleScriptErrorNumber"] as? Int) != -128)
                return
            }
            self.label.stringValue = T("updRestart")
            self.session?.finishTasksAndInvalidate()
            self.session = nil
            AppDelegate.relaunch(terminateAfter: 0.8)   // 自更新重启不算退出，不交还风扇
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error != nil && !cancelled {
            DispatchQueue.main.async { self.finish(failed: true) }
        }
    }

    private func finish(failed: Bool) {
        session?.finishTasksAndInvalidate()      // 不 invalidate 则 session 强引用 delegate 永不释放
        session = nil
        window.orderOut(nil)
        UpdateProgressController.active = nil
        if failed { onFail() }
    }
}

// MARK: - 赞赏窗口（内容由 Resources/donate.json 驱动，未配置的条目自动隐藏）

final class DonateController: NSObject {
    static var shared: DonateController?
    private var window: NSWindow?

    private func config() -> [String: Any] {
        guard let p = Bundle.main.path(forResource: "donate", ofType: "json"),
              let d = FileManager.default.contents(atPath: p),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return j
    }

    func show() {
        if let w = window { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let cfg = config()
        let links = (cfg["links"] as? [[String: String]] ?? []).filter { !($0["url"] ?? "").isEmpty }
        let qrs = (cfg["qr"] as? [[String: String]] ?? []).compactMap { item -> (String, NSImage)? in
            guard let f = item["image"],
                  let p = Bundle.main.path(forResource: (f as NSString).deletingPathExtension,
                                           ofType: (f as NSString).pathExtension),
                  let img = NSImage(contentsOfFile: p) else { return nil }
            return (item["label"] ?? "", img)
        }
        let coins = (cfg["crypto"] as? [[String: String]] ?? []).filter { !($0["address"] ?? "").isEmpty }

        let width: CGFloat = 420
        var y: CGFloat = 20
        let root = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 10))

        let heart = NSImageView(frame: NSRect(x: 24, y: y + 2, width: 20, height: 20))
        heart.image = sfSymbol("heart.fill", size: 16, weight: .medium, color: .systemPink)
        root.addSubview(heart)
        let title = NSTextField(labelWithString: T("donate").replacingOccurrences(of: "…", with: ""))
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        title.frame = NSRect(x: 50, y: y, width: width - 74, height: 24); y += 30
        root.addSubview(title)

        let intro = NSTextField(wrappingLabelWithString: T("donateIntro"))
        intro.font = .systemFont(ofSize: 12)
        intro.textColor = .secondaryLabelColor
        intro.preferredMaxLayoutWidth = width - 48
        // 高度按文字实际行数算：固定 34pt 在长语言下会截掉第三行
        let introH = ceil(intro.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width - 48, height: 400)).height ?? 34)
        intro.frame = NSRect(x: 24, y: y, width: width - 48, height: introH); y += introH + 10
        root.addSubview(intro)

        if !qrs.isEmpty {
            var x: CGFloat = 24
            for (label, img) in qrs.prefix(2) {
                let iv = NSImageView(frame: NSRect(x: x, y: y, width: 150, height: 150))
                iv.image = img
                iv.imageScaling = .scaleProportionallyUpOrDown
                root.addSubview(iv)
                let cap = NSTextField(labelWithString: label)
                cap.font = .systemFont(ofSize: 11)
                cap.textColor = .secondaryLabelColor
                cap.alignment = .center
                cap.frame = NSRect(x: x, y: y + 152, width: 150, height: 16)
                root.addSubview(cap)
                x += 170
            }
            y += 178
        }

        for l in links {
            let b = NSButton(title: l["label"] ?? "", target: self, action: #selector(openLink(_:)))
            b.bezelStyle = .rounded
            b.identifier = NSUserInterfaceItemIdentifier(l["url"] ?? "")
            b.frame = NSRect(x: 24, y: y, width: width - 48, height: 30); y += 36
            root.addSubview(b)
        }

        for c in coins {
            let lab = NSTextField(labelWithString: c["label"] ?? "")
            lab.font = .systemFont(ofSize: 11, weight: .medium)
            lab.frame = NSRect(x: 24, y: y, width: width - 48, height: 15); y += 17
            root.addSubview(lab)
            let addr = NSTextField(labelWithString: c["address"] ?? "")
            addr.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
            addr.textColor = .secondaryLabelColor
            addr.isSelectable = true
            addr.frame = NSRect(x: 24, y: y, width: width - 110, height: 16)
            root.addSubview(addr)
            let copy = NSButton(title: T("copyAddr"), target: self, action: #selector(copyAddr(_:)))
            copy.bezelStyle = .rounded
            copy.controlSize = .small
            copy.identifier = NSUserInterfaceItemIdentifier(c["address"] ?? "")
            copy.frame = NSRect(x: width - 80, y: y - 3, width: 56, height: 22)
            root.addSubview(copy)
            y += 24
        }

        let page = NSButton(title: T("openPage"), target: self, action: #selector(openPage))
        page.bezelStyle = .rounded
        page.frame = NSRect(x: 24, y: y + 6, width: width - 48, height: 30); y += 48
        root.addSubview(page)

        root.frame = NSRect(x: 0, y: 0, width: width, height: y)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: y),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Fanctl"
        w.isReleasedWhenClosed = false
        w.contentView = root
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
    }

    @objc private func openLink(_ s: NSButton) {
        if let u = s.identifier?.rawValue, let url = URL(string: u) { NSWorkspace.shared.open(url) }
    }

    @objc private func copyAddr(_ s: NSButton) {
        guard let a = s.identifier?.rawValue else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(a, forType: .string)
        s.title = T("copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { s.title = T("copyAddr") }
    }

    @objc private func openPage() {
        let p = config()["page"] as? String ?? "https://github.com/TomEageer/fanctl"
        if let url = URL(string: p) { NSWorkspace.shared.open(url) }
    }
}

// MARK: - 应用主体

/// 菜单栏按钮内容（只在变化时重绘）
enum BarContent: Equatable { case stale, battery, temp(Int), tempPower(Int, Int) }

func barContent(_ st: FanStatus?) -> BarContent {
    guard let st, !st.stale else { return .stale }           // 服务没在写状态：–°
    if st.mode == "battery" { return .battery }              // 电池模式 temp 为 null：图标而非 –°
    guard let t = st.temp else { return .stale }
    let ti = Int(tDisp(t).rounded())
    if AppDelegate.showPowerInBar(), let p = st.power, p > 0 { return .tempPower(ti, Int(p.rounded())) }
    return .temp(ti)
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var item: NSStatusItem?
    var menu: MenuContent?
    private var panelCtl: PanelController?
    var panel: PanelController {
        if let p = panelCtl { return p }
        let p = PanelController(app: self)
        panelCtl = p
        return p
    }
    var slowTimer: Timer?
    var fastTimer: Timer?
    var fastTicks = 0
    var lastBar: BarContent?
    var menuOpen = false
    var lastStatus: FanStatus?
    /// 最近一次写命令是否失败（目录不存在/无权限）；成功写入或重装成功后清除
    var cmdFailed = false
    var versionPrompted = false
    /// 本地乐观状态：点击后立刻显示新选中态，守护进程 3s 一拍才消费命令，期间不让旧状态把选中态"弹回去"
    var pendingMode: (idx: Int, until: Date)?
    var pendingProfile: (code: String, until: Date)?
    /// 语言切换/自更新重启、单实例退让、卸载、快照：这些退出都不是"用户退出"，不发 appquit
    static var suppressAppQuit = false

    var bannerItems: [NSMenuItem] = []
    var maxItem: NSMenuItem?
    var updItem: NSMenuItem?
    var quitItem: NSMenuItem?
    var mainQuitItem: NSMenuItem?

    static var agentPlistPath: String {
        NSHomeDirectory() + "/Library/LaunchAgents/io.fanctl.menubar.plist"
    }
    static func menuIconShown() -> Bool {
        UserDefaults.standard.object(forKey: "showMenuIcon") == nil
            ? true : UserDefaults.standard.bool(forKey: "showMenuIcon")
    }
    static func setLaunchAtLogin(_ on: Bool) {
        let fm = FileManager.default
        if on {
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>Label</key><string>io.fanctl.menubar</string>
            <key>ProgramArguments</key><array><string>\(Bundle.main.bundlePath)/Contents/MacOS/fanctl-bar</string></array>
            <key>RunAtLoad</key><true/>
            </dict></plist>
            """
            try? fm.createDirectory(atPath: NSHomeDirectory() + "/Library/LaunchAgents",
                                    withIntermediateDirectories: true)
            try? plist.write(toFile: agentPlistPath, atomically: true, encoding: .utf8)
        } else {
            try? fm.removeItem(atPath: agentPlistPath)
        }
    }

    /// 自重启（语言切换、自更新）：不算用户退出，不发 appquit；新实例带 --relaunched 等旧实例退干净
    static func relaunch(terminateAfter delay: Double = 0) {
        suppressAppQuit = true
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; open -n '\(Bundle.main.bundlePath)' --args --relaunched"]
        try? p.run()
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { NSApp.terminate(nil) }
        } else {
            NSApp.terminate(nil)
        }
    }

    private func otherInstances() -> [NSRunningApplication] {
        let myID = Bundle.main.bundleIdentifier ?? "io.fanctl.menubar"
        return NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == myID
                && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let dir = snapshotDir {
            // 快照模式：不建状态栏、不发命令、不弹安装/更新提示
            AppDelegate.suppressAppQuit = true
            Snapshot.run(app: self, dir: dir)
            NSApp.terminate(nil)
            return
        }
        // 自重启时旧实例可能还没退完：最多等 6 秒，否则会被下面的单实例守卫误杀
        if CommandLine.arguments.contains("--relaunched") {
            let deadline = Date().addingTimeInterval(6)
            while !otherInstances().isEmpty && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
        }
        // 单实例守卫：已有同 bundle id 实例在跑则直接退出（防手动启动/LaunchAgent 双开）。
        // 这次退出不能发 appquit，否则会把正在运行那个实例的风扇控制交还系统。
        if !otherInstances().isEmpty {
            AppDelegate.suppressAppQuit = true
            NSApp.terminate(nil)
            return
        }
        // 启动即告知服务：若上次是"退出应用"导致的暂停，恢复智能调速（用户手动暂停的不恢复）
        writeCmd("applaunch", refreshAfter: false)

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "…°"
        item = statusItem
        statusItem.menu = buildMenu()

        refresh()
        scheduleCommandRefresh()
        slowTimer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            self?.refresh()          // 只更新菜单栏文本；内容不变时 applyBar 会跳过重绘
            self?.maybePromptVersion()
        }
        RunLoop.main.add(slowTimer!, forMode: .common)

        buildMainMenu()
        applyMenuIconVisibility()
        if !FileManager.default.fileExists(atPath: daemonPlist) {
            promptInstall(firstRun: true)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.maybePromptVersion() }
        }
        // 每日一次静默自动检查
        let last = UserDefaults.standard.double(forKey: "lastUpdateCheck")
        if Date().timeIntervalSince1970 - last > 86400 {
            checkUpdates(interactive: false)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 覆盖所有用户退出路径（菜单退出、⌘Q、Dock 退出、注销）；同步写入后再退
        if !AppDelegate.suppressAppQuit && snapshotDir == nil
            && !UserDefaults.standard.bool(forKey: keepRunningKey) {
            writeCmd("appquit", refreshAfter: false)
        }
        return .terminateNow
    }

    // MARK: 菜单

    private func viewItem(_ v: NSView) -> NSMenuItem {
        let i = NSMenuItem()
        i.view = v
        return i
    }

    func makeItem(_ title: String, _ sel: Selector, symbol: String? = nil) -> NSMenuItem {
        let m = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        m.target = self
        if let symbol { m.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return m
    }

    func buildMenu() -> NSMenu {
        let m = MenuContent(app: self)
        menu = m
        let nsMenu = NSMenu()
        nsMenu.delegate = self
        nsMenu.autoenablesItems = false

        nsMenu.addItem(viewItem(m.headerHost))
        bannerItems = m.bannerHosts.map { host in
            let it = viewItem(host)
            it.isHidden = true
            nsMenu.addItem(it)
            return it
        }
        nsMenu.addItem(.separator())
        nsMenu.addItem(viewItem(m.chartHost))
        nsMenu.addItem(viewItem(m.speedHost))
        nsMenu.addItem(.separator())
        nsMenu.addItem(viewItem(m.modeHost))
        let mx = makeItem(T("maxSpeed"), #selector(cmdMax), symbol: "wind")
        maxItem = mx
        nsMenu.addItem(mx)
        nsMenu.addItem(.separator())
        nsMenu.addItem(makeItem(T("panel"), #selector(openPanel), symbol: "slider.horizontal.3"))

        let more = NSMenuItem(title: T("more"), action: nil, keyEquivalent: "")
        more.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil)
        let moreMenu = NSMenu()
        let langItem = NSMenuItem(title: T("language"), action: nil, keyEquivalent: "")
        langItem.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        let langMenu = NSMenu()
        let current = UserDefaults.standard.string(forKey: langOverrideKey)
        for (code, name) in langChoices {
            let li = NSMenuItem(title: code == nil ? T("langSystem") : name,
                                action: #selector(pickLang(_:)), keyEquivalent: "")
            li.target = self
            li.representedObject = code as Any?
            li.state = (code == current) ? .on : .off
            langMenu.addItem(li)
            if code == nil { langMenu.addItem(.separator()) }
        }
        langItem.submenu = langMenu
        moreMenu.addItem(langItem)
        moreMenu.addItem(.separator())
        moreMenu.addItem(makeItem(T("installSvc"), #selector(installService), symbol: "wrench.and.screwdriver"))
        let upd = makeItem(T("checkUpdate"), #selector(menuCheckUpdate), symbol: "arrow.triangle.2.circlepath")
        updItem = upd
        moreMenu.addItem(upd)
        moreMenu.addItem(makeItem(T("feedback"), #selector(openFeedback), symbol: "envelope"))
        moreMenu.addItem(makeItem(T("donate"), #selector(openDonate), symbol: "heart"))
        moreMenu.addItem(.separator())
        moreMenu.addItem(makeItem(T("uninstall"), #selector(uninstallApp), symbol: "trash"))
        more.submenu = moreMenu
        nsMenu.addItem(more)

        nsMenu.addItem(.separator())
        let q = makeItem(quitTitle(), #selector(quit), symbol: "power")
        quitItem = q
        nsMenu.addItem(q)
        return nsMenu
    }

    func quitTitle() -> String {
        T(UserDefaults.standard.bool(forKey: keepRunningKey) ? "quitKeep" : "quitHandBack")
    }

    func updateQuitTitles() {
        quitItem?.setTitleIfChanged(quitTitle())
        mainQuitItem?.setTitleIfChanged(quitTitle())
    }

    /// 顶栏左侧应用主菜单（程序坞模式/面板聚焦时可见）：版本 + 检查更新 + 退出
    func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        let ver = NSMenuItem(title: "Fanctl v\(appVersion)", action: nil, keyEquivalent: "")
        ver.isEnabled = false
        appMenu.addItem(ver)
        appMenu.addItem(.separator())
        let upd = NSMenuItem(title: T("checkUpdate"), action: #selector(menuCheckUpdate), keyEquivalent: "")
        upd.target = self
        appMenu.addItem(upd)
        let don = NSMenuItem(title: T("donate"), action: #selector(openDonate), keyEquivalent: "")
        don.target = self
        appMenu.addItem(don)
        appMenu.addItem(.separator())
        // ⌘Q 走 NSApplication.terminate → applicationShouldTerminate，同样会按设置发 appquit
        mainQuitItem = appMenu.addItem(withTitle: quitTitle(), action: #selector(NSApplication.terminate(_:)),
                                       keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = main
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === item?.menu else { return }     // 子菜单不参与
        menuOpen = true
        updateQuitTitles()
        fastTimer?.invalidate()                      // 关键：旧定时器必须先销毁
        fastTimer = nil
        refresh()
        self.menu?.chart.reload(force: true)   // 此刻菜单窗口尚未可见，必须绕过可见性守卫
        fastTicks = 0
        fastTimer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.menu?.chart.window?.isVisible == true else { return }
            self.refresh()
            self.fastTicks += 1
            if self.fastTicks % 3 == 0 { self.menu?.chart.reload() }
        }
        RunLoop.main.add(fastTimer!, forMode: .common)
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === item?.menu else { return }
        menuOpen = false
        fastTimer?.invalidate()
        fastTimer = nil
    }

    // MARK: 刷新

    func cmdChannelOK() -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: cmdDir, isDirectory: &isDir) && isDir.boolValue
            && access(cmdDir, W_OK | X_OK) == 0
    }

    /// 警示横幅（按优先级）：服务未运行 / 数据过期 / 命令投递失败 / 版本不匹配 / 服务报错
    func computeAlerts(_ st: FanStatus?) -> [UIAlert] {
        guard let st else {
            return [UIAlert(id: "down", text: T("svcDown"), actionTitle: T("installBtn"), action: .install)]
        }
        var out: [UIAlert] = []
        if st.stale {
            out.append(UIAlert(id: "stale", text: T("bannerStale"), actionTitle: T("fix"), action: .install))
        }
        if cmdFailed || !cmdChannelOK() {
            out.append(UIAlert(id: "cmd", text: T("bannerCmdFail"), actionTitle: T("fix"), action: .install))
        }
        if appVersion != "dev" {
            if let v = st.ver, Updater.isNewer(v, than: appVersion) {
                out.append(UIAlert(id: "vernew", text: String(format: T("bannerVerNewer"), "v" + v, "v" + appVersion),
                                   actionTitle: T("checkUpdateShort"), action: .updateApp))
            } else if st.ver == nil || Updater.isNewer(appVersion, than: st.ver!) {
                out.append(UIAlert(id: "ver", text: String(format: T("bannerVerOld"),
                                                           st.ver.map { "v" + $0 } ?? T("verLegacy"), "v" + appVersion),
                                   actionTitle: T("updateBtn"), action: .updateService))
            }
        }
        if !st.stale, let e = st.err {
            out.append(UIAlert(id: "err", text: errText(e), actionTitle: nil, action: .none))
        }
        return out
    }

    func shownMode(_ st: FanStatus?) -> Int {
        let real = modeSegIndex(st)
        if let p = pendingMode, p.until > Date(), p.idx != real { return p.idx }
        pendingMode = nil
        return real
    }

    func shownProfile(_ st: FanStatus?) -> String {
        let real = st?.profile ?? "balanced"
        if let p = pendingProfile, p.until > Date(), p.code != real { return p.code }
        pendingProfile = nil
        return real
    }

    func refresh() {
        let st = readStatus()
        lastStatus = st
        applyBar(barContent(st))
        guard let m = menu else { return }
        let alerts = computeAlerts(st)
        let changed = m.update(st, alerts: alerts, shownMode: shownMode(st), shownProfile: shownProfile(st))
        for (i, it) in bannerItems.enumerated() {
            let hide = m.bannerViews[i].isHidden
            if it.isHidden != hide { it.isHidden = hide }
            if changed { it.menu?.itemChanged(it) }
        }
        let ok = st?.controllable ?? false
        if let mx = maxItem {
            if mx.isEnabled != ok { mx.isEnabled = ok }
            let on: NSControl.StateValue = (st?.mode == "custom" && (st?.rpm ?? 0) >= fanMax - 50) ? .on : .off
            if mx.state != on { mx.state = on }
        }
    }

    /// 菜单 + 可见面板一起刷新
    func refreshAll() {
        refresh()
        if let p = panelCtl, p.window.isVisible { p.refresh() }
    }

    func scheduleCommandRefresh() {
        for d in [0.6, 3.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
                guard let self else { return }
                self.refreshAll()
                self.menu?.chart.reload()
                if let p = self.panelCtl, p.window.isVisible { p.chart.reload() }
            }
        }
    }

    static func showPowerInBar() -> Bool {
        UserDefaults.standard.object(forKey: "showPowerInBar") == nil
            ? true : UserDefaults.standard.bool(forKey: "showPowerInBar")
    }

    func applyBar(_ c: BarContent) {
        guard let btn = item?.button, c != lastBar else { return }
        lastBar = c
        AppDelegate.renderBar(c, into: btn)
    }

    static func renderBar(_ c: BarContent, into btn: NSButton) {
        switch c {
        case .battery:
            btn.attributedTitle = NSAttributedString()
            btn.title = ""
            let img = NSImage(systemSymbolName: "battery.75", accessibilityDescription: T("batteryMode"))
            img?.isTemplate = true
            btn.image = img
            btn.imagePosition = .imageOnly
            return
        default:
            btn.image = nil
            btn.imagePosition = .noImage
        }
        switch c {
        case .stale:
            btn.attributedTitle = NSAttributedString()
            btn.title = "–°"
        case .temp(let t):
            btn.attributedTitle = NSAttributedString()
            btn.title = "\(t)°"
        case .tempPower(let t, let p):
            // 主次字号：温度 11pt 半粗为主，功耗 8pt 为辅
            let pTop = NSMutableParagraphStyle()
            pTop.maximumLineHeight = 12; pTop.minimumLineHeight = 12; pTop.alignment = .center
            let pBot = NSMutableParagraphStyle()
            pBot.maximumLineHeight = 9; pBot.minimumLineHeight = 9; pBot.alignment = .center
            let attr = NSMutableAttributedString()
            attr.append(NSAttributedString(
                string: "\(t)°\n",
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                             .paragraphStyle: pTop, .baselineOffset: -3]))
            attr.append(NSAttributedString(
                string: "\(p)W",
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .medium),
                             .paragraphStyle: pBot, .baselineOffset: -3]))
            btn.title = ""
            btn.attributedTitle = attr
        case .battery:
            break
        }
    }

    // MARK: 命令

    /// 写命令文件。失败（目录不存在/无权限）时不再静默：置 cmdFailed，菜单/面板立即出警示横幅。
    @discardableResult
    func writeCmd(_ verb: String, refreshAfter: Bool = true) -> Bool {
        var ok = true
        do {
            try verb.write(toFile: cmdPath, atomically: true, encoding: .utf8)
        } catch {
            ok = false
            NSLog("fanctl: command '%@' not delivered: %@", verb, error.localizedDescription)
        }
        cmdFailed = !ok
        if refreshAfter {
            refreshAll()                 // 横幅立即出现/消失
            if ok { scheduleCommandRefresh() }
        }
        return ok
    }

    /// 模式分段：0 智能（resume）/ 1 手动（以当前实际转速 set）/ 2 系统（pause）
    func pickMode(_ idx: Int) {
        guard let st = readStatus() ?? lastStatus, st.controllable else { refreshAll(); return }
        var verb: String?
        switch idx {
        case 0: if modeSegIndex(st) != 0 { verb = "resume" }
        case 1: if st.mode != "custom" { verb = "set \(Int(max(st.act ?? 0, fanMin)))" }
        case 2: if st.mode != "paused" || st.pausedBy == "quit" { verb = "pause" }   // quit 暂停 → 记为用户暂停
        default: break
        }
        guard let v = verb else { refreshAll(); return }
        pendingMode = (idx, Date().addingTimeInterval(5))
        if !writeCmd(v) { pendingMode = nil; refreshAll() }
    }

    func pickProfile(_ code: String) {
        pendingProfile = (code, Date().addingTimeInterval(5))
        pendingMode = (0, Date().addingTimeInterval(5))       // 选性格即进入智能调速
        if !writeCmd("profile \(code)") { pendingProfile = nil; pendingMode = nil; refreshAll() }
    }

    func pickSpeed(_ rpm: Int) {
        pendingMode = (1, Date().addingTimeInterval(5))
        if !writeCmd("set \(rpm)") { pendingMode = nil; refreshAll() }
    }

    @objc func cmdMax() {
        pendingMode = (1, Date().addingTimeInterval(5))
        if !writeCmd("max") { pendingMode = nil; refreshAll() }
    }
    @objc func quit() { NSApp.terminate(nil) }    // → applicationShouldTerminate

    /// 横幅点击：先收起菜单，再走对应流程（授权框/模态框不能在菜单追踪期间弹）
    func performAlert(_ a: AlertAction) {
        item?.menu?.cancelTracking()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch a {
            case .install:       self.installService()
            case .updateService: self.promptInstall(firstRun: false)
            case .updateApp:     self.checkUpdates(interactive: true)
            case .none:          break
            }
        }
    }

    /// 服务版本旧/缺失：每次启动最多主动弹一次模态，其余时间只显示横幅
    func maybePromptVersion() {
        guard !versionPrompted, !menuOpen, snapshotDir == nil, appVersion != "dev",
              NSApp.modalWindow == nil, UpdateProgressController.active == nil,
              FileManager.default.fileExists(atPath: daemonPlist),
              let st = lastStatus, !st.stale else { return }
        let old = st.ver.map { Updater.isNewer(appVersion, than: $0) } ?? true
        guard old else { return }
        versionPrompted = true
        promptInstall(firstRun: false)
    }

    // MARK: 其它菜单动作

    @objc func menuCheckUpdate() { checkUpdates(interactive: true) }

    func checkUpdates(interactive: Bool) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheck")
        Updater.fetchLatest { [weak self] tag in
            guard let self else { return }
            guard let tag else {
                if interactive { self.simpleAlert(T("checkFailed")) }
                return
            }
            if Updater.isNewer(tag, than: appVersion) {
                self.updItem?.title = String(format: T("updateAvail"), tag)
                guard interactive else { return }      // 静默检查只改菜单标题，不抢焦点弹框
                NSApp.activate(ignoringOtherApps: true)
                let a = NSAlert()
                a.messageText = "\(T("newVer"))：v\(tag)"
                a.informativeText = "Fanctl v\(appVersion) → v\(tag)"
                a.addButton(withTitle: T("updateNow"))
                a.addButton(withTitle: T("laterBtn"))
                if a.runModal() == .alertFirstButtonReturn {
                    UpdateProgressController(onFail: { self.simpleAlert(T("updFailed")) }).start()
                }
            } else if interactive {
                self.simpleAlert("\(T("upToDate"))（v\(appVersion)）")
            }
        }
    }

    func simpleAlert(_ msg: String) {
        NSApp.activate(ignoringOtherApps: true)      // 菜单栏应用不激活时弹框会落在其它窗口后面
        let a = NSAlert()
        a.messageText = "Fanctl"
        a.informativeText = msg
        a.runModal()
    }

    @objc func openPanel() { panel.show() }

    @objc func pickLang(_ sender: NSMenuItem) {
        applyLanguage(sender.representedObject as? String)
    }

    func applyLanguage(_ code: String?) {
        if let code {
            UserDefaults.standard.set(code, forKey: langOverrideKey)
        } else {
            UserDefaults.standard.removeObject(forKey: langOverrideKey)
        }
        UserDefaults.standard.synchronize()
        // 界面语言在启动时固化，切换后自动重启应用生效（不算退出，不交还风扇）
        AppDelegate.relaunch()
    }

    @objc func openDonate() {
        if DonateController.shared == nil { DonateController.shared = DonateController() }
        DonateController.shared?.show()
    }

    @objc func uninstallApp() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = T("uninstall")
        a.informativeText = T("uninstallMsg")
        a.alertStyle = .warning
        a.addButton(withTitle: T("uninstall"))
        a.addButton(withTitle: T("cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let script = "do shell script \"/bin/bash '\(uninstallTool)'\" with administrator privileges"
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
        if err == nil {
            AppDelegate.suppressAppQuit = true       // 服务已卸载，无需也无法再发 appquit
            NSApp.terminate(nil)
        }
        else if (err?["NSAppleScriptErrorNumber"] as? Int) != -128 { simpleAlert(T("updFailed")) }
    }

    @objc func openFeedback() {
        NSWorkspace.shared.open(URL(string: "mailto:\(feedbackEmail)?subject=Fanctl%20Feedback")!)
    }

    func applyMenuIconVisibility() {
        let show = AppDelegate.menuIconShown()
        item?.isVisible = show
        NSApp.setActivationPolicy(show ? .accessory : .regular)
        if !show { panel.show() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        panel.show()
        return true
    }

    func promptInstall(firstRun: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = firstRun ? T("installTitle") : T("updateTitle")
        var info = T("installMsg")
        if !firstRun, let st = lastStatus {
            info += "\n\n\(T("svcLabel")): \(st.ver.map { "v" + $0 } ?? T("verLegacy")) → v\(appVersion)"
        }
        alert.informativeText = info
        alert.addButton(withTitle: firstRun ? T("installBtn") : T("updateBtn"))
        alert.addButton(withTitle: T("laterBtn"))
        guard alert.runModal() == .alertFirstButtonReturn,
              let res = Bundle.main.resourcePath else { return }
        let cmd = "/bin/bash '\(res)/install-helper.sh' '\(res)'"
        let script = "do shell script \"\(cmd.replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
        var err: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&err)
        if let err {
            // -128 = 用户在密码框点了取消，不算错误，静默返回
            if (err["NSAppleScriptErrorNumber"] as? Int) == -128 { return }
            let fail = NSAlert()
            fail.messageText = T("failTitle")
            fail.informativeText = T("failMsg")
            fail.runModal()
        } else {
            cmdFailed = false                 // 重装会重建 cmd 目录权限
            refreshAll()
            scheduleCommandRefresh()
            simpleAlert(T("installDone"))
        }
    }

    @objc func installService() { promptInstall(firstRun: !FileManager.default.fileExists(atPath: daemonPlist)) }
}

// MARK: - 快照（FANCTL_SNAPSHOT）：无需权限地渲染界面，便于自测与截图

enum Snapshot {
    static func run(app: AppDelegate, dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for (name, apName) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            guard let ap = NSAppearance(named: apName) else { continue }
            NSApp.appearance = ap
            let st = readStatus()
            app.lastStatus = st
            let alerts = app.computeAlerts(st)

            let p = PanelController(app: app, snapshot: true)
            p.window.appearance = ap
            p.syncChecks()
            p.update(st, alerts: alerts)
            p.chart.reload(force: true)
            p.doc.layoutSubtreeIfNeeded()
            render(p.doc, appearance: ap, to: dir + "/panel-\(name).png")
            if envValue("FANCTL_SNAPSHOT_WINDOW") != nil {
                // 校验真实窗口布局（滚动视图 + 透明标题栏让位），不含系统标题栏按钮
                let pw = PanelController(app: app)
                pw.window.appearance = ap
                pw.syncChecks()
                pw.update(st, alerts: alerts)
                pw.chart.reload(force: true)
                pw.fitWindow()
                if let cv = pw.window.contentView {
                    cv.layoutSubtreeIfNeeded()
                    render(cv, appearance: ap, to: dir + "/panel-window-\(name).png")
                }
            }

            let m = MenuContent(app: app)
            m.update(st, alerts: alerts, shownMode: modeSegIndex(st), shownProfile: st?.profile ?? "balanced")
            m.chart.reload(force: true)
            let preview = menuPreview(m, st: st, app: app)
            let win = NSWindow(contentRect: preview.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            win.appearance = ap
            win.contentView = preview
            render(preview, appearance: ap, to: dir + "/menu-\(name).png")
        }
        // 真实 NSMenu 的布局宽度：普通菜单项文字过长会把菜单撑宽到 320 以上，自定义 view 就会对不齐
        let real = app.buildMenu()
        let w1 = real.size.width
        app.quitItem?.title = T("quitKeep")
        let w2 = real.size.width
        let line = String(format: "lang=%@ menuWidth(quitHandBack)=%.0f menuWidth(quitKeep)=%.0f limit=%.0f\n",
                          uiLang, w1, w2, MenuContent.width)
        try? line.write(toFile: dir + "/menu-width.txt", atomically: true, encoding: .utf8)
        print(line, terminator: "")
    }

    /// 把菜单里的自定义 view 竖着拼起来，普通菜单项用文字行模拟；顶部附菜单栏按钮预览
    static func menuPreview(_ m: MenuContent, st: FanStatus?, app: AppDelegate) -> NSView {
        let w = MenuContent.width
        let root = FlippedView(frame: NSRect(x: 0, y: 0, width: w, height: 10))
        var y: CGFloat = 0

        let bar = NSButton(title: "", target: nil, action: nil)
        bar.isBordered = false
        AppDelegate.renderBar(barContent(st), into: bar)
        bar.sizeToFit()
        bar.frame = NSRect(x: w - max(bar.frame.width, 24) - 12, y: 3, width: max(bar.frame.width, 24), height: 22)
        root.addSubview(bar)
        let barLabel = NSTextField(labelWithString: "menu bar →")
        barLabel.font = .systemFont(ofSize: 10)
        barLabel.textColor = .tertiaryLabelColor
        barLabel.sizeToFit()
        barLabel.frame.origin = NSPoint(x: bar.frame.minX - barLabel.frame.width - 6, y: 8)
        root.addSubview(barLabel)
        y = 28
        func sep() {
            let h = HairlineView(frame: NSRect(x: 12, y: y + 4, width: w - 24, height: 1))
            root.addSubview(h)
            y += 9
        }
        sep()
        func host(_ v: MenuHostView) {
            v.fit()
            v.frame.origin = NSPoint(x: 0, y: y)
            root.addSubview(v)
            y += v.frame.height
        }
        func row(_ symbol: String, _ title: String, chevron: Bool = false, enabled: Bool = true) {
            let r = FlippedView(frame: NSRect(x: 0, y: y, width: w, height: 22))
            let iv = NSImageView(frame: NSRect(x: 14, y: 3, width: 16, height: 16))
            iv.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            iv.contentTintColor = enabled ? .labelColor : .tertiaryLabelColor
            r.addSubview(iv)
            let l = NSTextField(labelWithString: title)
            l.font = .menuFont(ofSize: 13)
            l.textColor = enabled ? .labelColor : .tertiaryLabelColor
            l.frame = NSRect(x: 38, y: 3, width: w - 60, height: 17)
            r.addSubview(l)
            if chevron {
                let cv = NSImageView(frame: NSRect(x: w - 24, y: 5, width: 10, height: 12))
                cv.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
                cv.contentTintColor = .secondaryLabelColor
                r.addSubview(cv)
            }
            root.addSubview(r)
            y += 22
        }
        host(m.headerHost)
        for (i, b) in m.bannerViews.enumerated() where !b.isHidden { host(m.bannerHosts[i]) }
        sep()
        host(m.chartHost)
        host(m.speedHost)
        sep()
        host(m.modeHost)
        row("wind", T("maxSpeed"), enabled: st?.controllable ?? false)
        sep()
        row("slider.horizontal.3", T("panel"))
        row("ellipsis.circle", T("more"), chevron: true)
        sep()
        row("power", app.quitTitle())
        y += 6
        root.setFrameSize(NSSize(width: w, height: y))
        return root
    }

    static func render(_ view: NSView, appearance: NSAppearance, to path: String) {
        view.layoutSubtreeIfNeeded()
        let b = view.bounds
        guard b.width > 0, b.height > 0 else { return }
        let scale: CGFloat = 2
        func newRep() -> NSBitmapImageRep? {
            let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(b.width * scale),
                                     pixelsHigh: Int(b.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0)
            r?.size = b.size
            return r
        }
        var out: NSBitmapImageRep?
        appearance.performAsCurrentDrawingAppearance {
            guard let rep = newRep(), let final = newRep(),
                  let ctx = NSGraphicsContext(bitmapImageRep: final) else { return }
            view.cacheDisplay(in: b, to: rep)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: b.size).fill()
            rep.draw(in: NSRect(origin: .zero, size: b.size), from: .zero, operation: .sourceOver,
                     fraction: 1, respectFlipped: false, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            out = final
        }
        if let data = out?.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
