import 'package:flutter_test/flutter_test.dart';
import 'package:penhas/app/shared/utils/date_time_format.dart';

void main() {
  group('formatLocalDateTime', () {
    test(
      'renders a UTC instant in the device time zone as dd/MM/yyyy HH:mm:ss',
      () {
        // arrange
        final declared = DateTime.utc(2026, 12, 4, 11, 56, 21, 990);
        final local = declared.toLocal();
        final expected = '${local.day.toString().padLeft(2, '0')}/'
            '${local.month.toString().padLeft(2, '0')}/${local.year} '
            '${local.hour.toString().padLeft(2, '0')}:56:21';

        // act
        final actual = formatLocalDateTime(declared);

        // assert
        expect(actual, expected);
      },
    );

    test(
      'leaves a local value in place instead of shifting it',
      () {
        // arrange
        final local = DateTime(2026, 1, 2, 3, 4, 5);

        // act
        final actual = formatLocalDateTime(local);

        // assert
        expect(actual, '02/01/2026 03:04:05');
      },
    );
  });

  group('formatDeclaredInstant', () {
    test(
      'converts a declared UTC instant to the device time zone',
      () {
        // arrange
        const declared = '2026-12-04T11:56:21.990Z';

        // act
        final actual = formatDeclaredInstant(declared);

        // assert
        expect(actual, formatLocalDateTime(DateTime.parse(declared)));
        expect(actual, isNot(contains('Z')));
        expect(
            actual, matches(RegExp(r'^\d{2}/\d{2}/\d{4} \d{2}:\d{2}:\d{2}$')));
      },
    );

    test(
      'honours an explicit offset other than Z',
      () {
        // arrange
        const declared = '2026-12-04T08:56:21-03:00';

        // act & assert
        expect(formatDeclaredInstant(declared),
            formatLocalDateTime(DateTime.parse(declared)));
      },
    );

    test(
      'keeps the declared text when there is no time zone to convert',
      () {
        // arrange
        const naive = '2026-12-04T11:56:21';

        // act & assert
        expect(formatDeclaredInstant(naive), naive);
        expect(formatDeclaredInstant('unknown'), 'unknown');
        expect(formatDeclaredInstant(''), '');
      },
    );
  });
}
