import 'package:flutter_test/flutter_test.dart';

class HttpBinding extends AutomatedTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
}
