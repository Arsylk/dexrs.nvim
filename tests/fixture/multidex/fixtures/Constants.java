package fixtures;

public class Constants {
    public static Class<?> arrayCls() {
        return int[][].class;
    }

    public static boolean boolConst() {
        return true;
    }

    public static byte byteConst() {
        return (byte) 0x7F;
    }

    public static char charConst() {
        return 'Z';
    }

    public static char charHigh() {
        return '\uffff';
    }

    public static Class<?> cls() {
        return Constants.class;
    }

    public static int const16() {
        return 1000;
    }

    public static int const16Neg() {
        return -30000;
    }

    public static int const32() {
        return 123456789;
    }

    public static int const32Neg() {
        return -123456789;
    }

    public static int const4() {
        return 7;
    }

    public static int const4Neg() {
        return -8;
    }

    public static int constHigh16() {
        return 2130706432;
    }

    public static int constHigh16Neg() {
        return Integer.MIN_VALUE;
    }

    public static double doubleNeg() {
        return -1.0d;
    }

    public static double doubleOne() {
        return 1.0d;
    }

    public static double doublePi() {
        return 3.141592653589793d;
    }

    public static double doubleTwo() {
        return 2.0d;
    }

    public static float floatNeg() {
        return -2.5f;
    }

    public static float floatOne() {
        return 1.0f;
    }

    public static float floatPi() {
        return 3.14159f;
    }

    public static int manyConsts(int x) {
        int a = 7;
        int b = 1000;
        int c = 2130706432;
        int d = 123456789;
        if (x > 0) {
            a = -8;
            b = -30000;
            c = 305397760;
            d = -1;
        }
        return x + a + b + c + d;
    }

    public static long manyWideConsts(int x) {
        long a = 42L;
        long b = 100000L;
        long c = 4611686018427387904L;
        long d = 81985529216486895L;
        if (x > 0) {
            a = -42L;
            b = -100000L;
            c = -4611686018427387904L;
            d = -2L;
        }
        return (long) x + a + b + c + d;
    }

    public static Object nul() {
        return null;
    }

    public static Class<?> primitiveCls() {
        return int.class;
    }

    public static short shortConst() {
        return (short) -1234;
    }

    public static String str() {
        return "hello constants";
    }

    public static long wide16() {
        return 42L;
    }

    public static long wide16Neg() {
        return -42L;
    }

    public static long wide32() {
        return 100000L;
    }

    public static long wide32Neg() {
        return -100000L;
    }

    public static long wide64() {
        return 81985529216486895L;
    }

    public static long wideHigh16() {
        return 4611686018427387904L;
    }
}
