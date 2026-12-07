import 'package:flutter/material.dart';

abstract final class ChatColors {
  static const ink = Color(0xff202629);
  static const muted = Color(0xff899194);
  static const border = Color(0xffe9edeb);
  static const canvas = Color(0xfff7f9f8);
  static const green = Color(0xff24a77b);
  static const paleGreen = Color(0xffe8f5ee);
  static const bubble = Color(0xffdff3e8);
}

ThemeData chatTheme() => ThemeData(
  useMaterial3: true,
  fontFamily: 'Microsoft YaHei',
  colorScheme: ColorScheme.fromSeed(seedColor: ChatColors.green, primary: ChatColors.green, surface: Colors.white),
  scaffoldBackgroundColor: Colors.white,
  dividerColor: ChatColors.border,
  textTheme: const TextTheme(
    bodyMedium: TextStyle(fontSize: 14, color: ChatColors.ink, height: 1.6),
    bodySmall: TextStyle(fontSize: 12, color: ChatColors.muted),
    titleMedium: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: ChatColors.ink),
  ),
  iconTheme: const IconThemeData(size: 21, color: Color(0xff6f7b76)),
  inputDecorationTheme: InputDecorationTheme(
    filled: true,
    fillColor: ChatColors.canvas,
    border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
    enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: ChatColors.green),
    ),
    contentPadding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
  ),
  filledButtonTheme: FilledButtonThemeData(
    style: FilledButton.styleFrom(
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
    ),
  ),
  dialogTheme: DialogThemeData(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18))),
  tooltipTheme: const TooltipThemeData(waitDuration: Duration(milliseconds: 500)),
);

class BrandMark extends StatelessWidget {
  final double size;
  const BrandMark({this.size = 38, super.key});
  @override
  Widget build(BuildContext context) => Image.asset('assets/island.png', width: size, height: size, excludeFromSemantics: true);
}
