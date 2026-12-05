import '../../models/strings.dart';

String bagdarText(String en, String ru, String kk) => switch (S.current) {
  AppLanguage.en => en,
  AppLanguage.ru => ru,
  AppLanguage.kk => kk,
};

const bagdarLanguages = {
  AppLanguage.kk: 'Қазақша',
  AppLanguage.ru: 'Русский',
  AppLanguage.en: 'English',
};

String get scanPurpose => bagdarText(
  'Use your camera to check for possible obstacles while standing still.',
  'Оставайтесь на месте и используйте камеру, чтобы проверить, есть ли рядом препятствия.',
  'Орныңызда тұрып, айналада кедергі бар-жоғын камерамен тексеріңіз.',
);

String get scanLimits => bagdarText(
  'Bagdar can miss obstacles or judge distance incorrectly, especially in dim light or with a covered lens.',
  'Bagdar может пропустить препятствие или ошибиться в оценке расстояния, особенно при слабом свете или закрытом объективе.',
  'Жарық аз болса немесе объектив жабылып қалса, Bagdar кедергіні байқамай қалуы не қашықтықты қате бағалауы мүмкін.',
);

String get mobilityAids => bagdarText(
  'Keep using your white cane, guide dog, or usual mobility techniques.',
  'Продолжайте пользоваться белой тростью, собакой-проводником или привычными способами ориентирования.',
  'Ақ таяғыңызды, жетектеуші итіңізді немесе өзіңіз үйренген жүріп-тұру тәсілдерін қолдана беріңіз.',
);

String get silenceLimit => bagdarText(
  'Silence does not mean the area is clear.',
  'Отсутствие предупреждений не означает, что препятствий нет.',
  'Ескерту естілмесе де, айналада кедергі болуы мүмкін.',
);

String get cameraPurpose => bagdarText(
  'Camera access lets Bagdar check the area in front of your phone. You can change access in your device settings.',
  'Доступ к камере нужен, чтобы Bagdar мог осмотреть пространство перед телефоном. Доступ можно изменить в настройках устройства.',
  'Bagdar телефонның алдындағы кеңістікті тексеруі үшін камераға рұқсат қажет. Оны құрылғы баптауларынан өзгерте аласыз.',
);

String get checkBeforeScan => bagdarText(
  'Before scanning, Bagdar checks your alerts, camera and phone position.',
  'Перед сканированием Bagdar проверит сигналы, камеру и положение телефона.',
  'Сканерлеу алдында Bagdar ескерту сигналдарын, камераны және телефонның қалпын тексереді.',
);

String get replayIntroduction => bagdarText(
  'Review the introduction',
  'Посмотреть введение ещё раз',
  'Кіріспені қайта қарау',
);

String get returnHome =>
    bagdarText('Back to home', 'На главный экран', 'Басты бетке');

String get scanningLabel =>
    bagdarText('Scanning', 'Сканирование', 'Сканерленіп жатыр');

String get scanPausedLabel => bagdarText(
  'Scanning paused',
  'Сканирование приостановлено',
  'Сканерлеу кідіртілді',
);

String get readStepAloud => bagdarText(
  'Read this step aloud',
  'Прочитать этот шаг вслух',
  'Осы қадамды дауыстап оқу',
);
