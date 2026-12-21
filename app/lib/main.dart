import 'package:flutter/material.dart';

import 'ui/editor_page.dart';
import 'ui/widgets.dart';

void main(List<String> args) {
  // A photo path may be passed on the command line ("Open with" / drag onto the icon).
  final photo = args.where((a) => !a.startsWith('-')).firstOrNull;
  runApp(AcgApp(initialPhoto: photo));
}

ThemeData buildTheme(String? fontFamily) {
  const pill = StadiumBorder();
  final shape12 = RoundedRectangleBorder(borderRadius: BorderRadius.circular(12));
  return ThemeData(
    brightness: Brightness.dark,
    fontFamily: fontFamily ?? 'Pretendard',
    colorScheme: ColorScheme.fromSeed(seedColor: accent, brightness: Brightness.dark).copyWith(
      primary: accent,
      onPrimary: onAccent,
      secondaryContainer: raisedColor,
      onSecondaryContainer: Colors.white,
      surfaceContainerHighest: cardColor,
      surfaceTint: Colors.transparent,
      outline: borderColor,
      outlineVariant: borderColor,
      surface: surfaceColor,
    ),
    scaffoldBackgroundColor: bgColor,
    splashFactory: InkSparkle.splashFactory,
    dialogTheme: DialogThemeData(
      backgroundColor: const Color(0xFF1C1C1E),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      titleTextStyle: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700, letterSpacing: -0.3, color: Colors.white),
    ),
    // Filter pills: graphite when off, deep lavender with white text when on. (A white
    // pill relied on a state-dependent label color that Material merges away, so the
    // selected label came out white on white.)
    chipTheme: ChipThemeData(
      backgroundColor: cardColor,
      selectedColor: selectedFill,
      checkmarkColor: accent,
      side: BorderSide.none,
      shape: const StadiumBorder(),
      labelStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: Colors.white),
      secondaryLabelStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Colors.white),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: const Color(0xFF1C1C1E),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: fieldColor,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: borderColor)),
      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: accent)),
      hintStyle: const TextStyle(color: Color(0xFF6A6A72)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: pill,
        backgroundColor: accent,
        foregroundColor: onAccent,
        disabledBackgroundColor: const Color(0xFF2E2E33),
        textStyle: const TextStyle(fontWeight: FontWeight.w700),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        shape: pill,
        side: const BorderSide(color: Color(0xFF3A3A40)),
        foregroundColor: Colors.white,
        textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      ),
    ),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(shape: pill, foregroundColor: accent)),
    iconButtonTheme: IconButtonThemeData(style: IconButton.styleFrom(foregroundColor: const Color(0xFFD6D6DC))),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        shape: const WidgetStatePropertyAll(pill),
        side: const WidgetStatePropertyAll(BorderSide(color: borderColor)),
        backgroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? selectedFill : fieldColor),
        foregroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? Colors.white : textDim),
        iconColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? accent : textDim),
        textStyle: const WidgetStatePropertyAll(TextStyle(fontWeight: FontWeight.w600, fontSize: 12.5)),
      ),
    ),
    switchTheme: SwitchThemeData(
      trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? accent : const Color(0xFF39393D)),
      thumbColor: const WidgetStatePropertyAll(Colors.white),
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
    ),
    checkboxTheme: CheckboxThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      fillColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? accent : Colors.transparent),
      checkColor: const WidgetStatePropertyAll(onAccent),
    ),
    radioTheme: RadioThemeData(
      fillColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? accent : textDim),
    ),
    progressIndicatorTheme: const ProgressIndicatorThemeData(color: accent, linearTrackColor: raisedColor),
    sliderTheme: const SliderThemeData(thumbColor: Colors.white, activeTrackColor: accent, inactiveTrackColor: raisedColor),
    dividerColor: borderColor,
    listTileTheme: ListTileThemeData(shape: shape12),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(color: const Color(0xFF2C2C2E), borderRadius: BorderRadius.circular(8)),
      textStyle: const TextStyle(fontSize: 12, color: Colors.white),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: const Color(0xFF2C2C2E),
      contentTextStyle: const TextStyle(color: Colors.white, fontWeight: FontWeight.w500),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    scrollbarTheme: const ScrollbarThemeData(thumbColor: WidgetStatePropertyAll(Color(0x33FFFFFF)), radius: Radius.circular(8)),
    useMaterial3: true,
  );
}

class AcgApp extends StatelessWidget {
  const AcgApp({super.key, this.initialPhoto, this.initialTab = 0, this.fontFamily});
  final String? initialPhoto;
  final int initialTab;
  final String? fontFamily;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ACG - AI Color Grading',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(fontFamily),
      home: EditorPage(initialPhoto: initialPhoto, initialTab: initialTab),
    );
  }
}
