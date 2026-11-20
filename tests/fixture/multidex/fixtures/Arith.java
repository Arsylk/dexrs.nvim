package fixtures;

public class Arith {
    public static int allConversions(int i, long l, float f, double d) {
        return (byte) i + (char) i + (short) i + (int) (long) i + (int) (float) i + (int) (double) i + (int) l + (int) (float) l + (int) (double) l + (int) f + (int) (long) f + (int) (double) f + (int) d + (int) (long) d + (int) (float) d;
    }

    public static int cmpDoubleFull(double a, double b) {
        if (a <= b) {
            return -1;
        }
        if (!(a >= b)) {
            return 0;
        }
        return 1;
    }

    public static int cmpFloatFull(float a, float b) {
        if (a < b) {
            return -1;
        }
        if (!(a > b)) {
            return 0;
        }
        return 1;
    }

    public static int cmpLong(long a, long b) {
        int i = a >= b ? (a <= b ? 0 : 1) : -1;
        return i;
    }

    public static boolean cmpgDouble(double a, double b) {
        return a < b;
    }

    public static boolean cmpgFloat(float a, float b) {
        return a < b;
    }

    public static boolean cmplDouble(double a, double b) {
        return a > b;
    }

    public static boolean cmplFloat(float a, float b) {
        return a > b;
    }

    public static double double2addr(double a, double b) {
        double r = a;
        r = a + b;
        r -= b;
        r *= b;
        r /= b;
        r %= b;
        return r;
    }

    public static double doubleAdd(double a, double b) {
        return a + b;
    }

    public static double doubleDiv(double a, double b) {
        return a / b;
    }

    public static double doubleMul(double a, double b) {
        return a * b;
    }

    public static double doubleRem(double a, double b) {
        return a % b;
    }

    public static double doubleSub(double a, double b) {
        return a - b;
    }

    public static float doubleToFloat(double a) {
        return (float) a;
    }

    public static int doubleToInt(double a) {
        return (int) a;
    }

    public static long doubleToLong(double a) {
        return (long) a;
    }

    public static float float2addr(float a, float b) {
        float r = a;
        r = a + b;
        r -= b;
        r *= b;
        r /= b;
        r %= b;
        return r;
    }

    public static float floatAdd(float a, float b) {
        return a + b;
    }

    public static float floatDiv(float a, float b) {
        return a / b;
    }

    public static float floatMul(float a, float b) {
        return a * b;
    }

    public static float floatRem(float a, float b) {
        return a % b;
    }

    public static float floatSub(float a, float b) {
        return a - b;
    }

    public static double floatToDouble(float a) {
        return (double) a;
    }

    public static int floatToInt(float a) {
        return (int) a;
    }

    public static long floatToLong(float a) {
        return (long) a;
    }

    public static boolean ifBool(boolean z) {
        return z ^ true;
    }

    public static int ifEq(int a, int b) {
        if (a != b) {
            return 0;
        }
        return 1;
    }

    public static int ifEqLoop(int a, int b) {
        int n = 0;
        while (a == b) {
            a++;
            n++;
        }
        while (a != b) {
            a--;
            n++;
        }
        return n;
    }

    public static int ifEqz(int a) {
        if (a != 0) {
            return 0;
        }
        return 1;
    }

    public static int ifGe(int a, int b) {
        if (a < b) {
            return 0;
        }
        return 1;
    }

    public static int ifGez(int a) {
        if (a < 0) {
            return 0;
        }
        return 1;
    }

    public static int ifGt(int a, int b) {
        if (a <= b) {
            return 0;
        }
        return 1;
    }

    public static int ifGtLoop(int a, int b) {
        int n = 0;
        while (a > b) {
            a--;
            n++;
        }
        while (a <= b) {
            a++;
            n++;
        }
        return n;
    }

    public static int ifGtz(int a) {
        if (a <= 0) {
            return 0;
        }
        return 1;
    }

    public static int ifLe(int a, int b) {
        if (a > b) {
            return 0;
        }
        return 1;
    }

    public static int ifLez(int a) {
        if (a > 0) {
            return 0;
        }
        return 1;
    }

    public static int ifLt(int a, int b) {
        if (a >= b) {
            return 0;
        }
        return 1;
    }

    public static int ifLtLoop(int a, int b) {
        int n = 0;
        while (a < b) {
            a++;
            n++;
        }
        while (a >= b) {
            a--;
            n++;
        }
        return n;
    }

    public static int ifLtz(int a) {
        if (a >= 0) {
            return 0;
        }
        return 1;
    }

    public static int ifNe(int a, int b) {
        if (a == b) {
            return 0;
        }
        return 1;
    }

    public static int ifNez(int a) {
        if (a == 0) {
            return 0;
        }
        return 1;
    }

    public static boolean ifNonNull(Object o) {
        return o != null;
    }

    public static boolean ifNull(Object o) {
        return o == null;
    }

    public static boolean ifRef(Object a, Object b) {
        return a == b;
    }

    public static int ifzLoop(int a) {
        int n = 0;
        while (a > 0) {
            a--;
            n++;
        }
        while (a < 0) {
            a++;
            n++;
        }
        while (a != 0) {
            a = 0;
        }
        do {
            n++;
        } while (n <= 0);
        return n;
    }

    public static int int2addr(int a, int b) {
        int r = a;
        r = a + b;
        r -= b;
        r *= b;
        r /= b;
        r %= b;
        r &= b;
        r |= b;
        r ^= b;
        r <<= b;
        r >>= b;
        r >>>= b;
        return r;
    }

    public static int intAdd(int a, int b) {
        return a + b;
    }

    public static int intAnd(int a, int b) {
        return a & b;
    }

    public static int intDiv(int a, int b) {
        return a / b;
    }

    public static int intLit16(int a) {
        int r = a + 300;
        r *= 300;
        r /= 301;
        r %= 1000;
        r &= 0x1234;
        r |= 0x1000;
        r ^= 0xFFF;
        r = 300 - r;
        return r;
    }

    public static int intLit8(int a) {
        int r = a + 5;
        r -= 3;
        r *= 7;
        r /= 3;
        r %= 5;
        r &= 0xF;
        r |= 0x10;
        r ^= 0x55;
        r <<= 3;
        r >>= 2;
        r >>>= 1;
        r = 5 - r;
        return r;
    }

    public static int intMul(int a, int b) {
        return a * b;
    }

    public static int intOr(int a, int b) {
        return a | b;
    }

    public static int intRem(int a, int b) {
        return a % b;
    }

    public static int intShl(int a, int b) {
        return a << b;
    }

    public static int intShr(int a, int b) {
        return a >> b;
    }

    public static int intSub(int a, int b) {
        return a - b;
    }

    public static byte intToByte(int a) {
        return (byte) a;
    }

    public static char intToChar(int a) {
        return (char) a;
    }

    public static double intToDouble(int a) {
        return (double) a;
    }

    public static float intToFloat(int a) {
        return (float) a;
    }

    public static long intToLong(int a) {
        return (long) a;
    }

    public static short intToShort(int a) {
        return (short) a;
    }

    public static int intUshr(int a, int b) {
        return a >>> b;
    }

    public static int intXor(int a, int b) {
        return a ^ b;
    }

    public static long long2addr(long a, long b, int s) {
        long r = a;
        r = a + b;
        r -= b;
        r *= b;
        r /= b;
        r %= b;
        r &= b;
        r |= b;
        r ^= b;
        r <<= s;
        r >>= s;
        r >>>= s;
        return r;
    }

    public static long longAdd(long a, long b) {
        return a + b;
    }

    public static long longAnd(long a, long b) {
        return a & b;
    }

    public static long longDiv(long a, long b) {
        return a / b;
    }

    public static long longMul(long a, long b) {
        return a * b;
    }

    public static long longOr(long a, long b) {
        return a | b;
    }

    public static long longRem(long a, long b) {
        return a % b;
    }

    public static long longShl(long a, int b) {
        return a << b;
    }

    public static long longShr(long a, int b) {
        return a >> b;
    }

    public static long longSub(long a, long b) {
        return a - b;
    }

    public static double longToDouble(long a) {
        return (double) a;
    }

    public static float longToFloat(long a) {
        return (float) a;
    }

    public static int longToInt(long a) {
        return (int) a;
    }

    public static long longUshr(long a, int b) {
        return a >>> b;
    }

    public static long longXor(long a, long b) {
        return a ^ b;
    }

    public static double negDouble(double a) {
        return -a;
    }

    public static float negFloat(float a) {
        return -a;
    }

    public static int negInt(int a) {
        return -a;
    }

    public static long negLong(long a) {
        return -a;
    }

    public static int notInt(int a) {
        return ~a;
    }

    public static long notLong(long a) {
        return ~a;
    }
}
