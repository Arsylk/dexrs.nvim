package fixtures;

public class StaticValues {
    public static final boolean BOOL_FALSE = false;

    public static final boolean BOOL_TRUE = true;

    public static final byte BYTE = (byte) 0xF9;

    public static final char CHAR = 'Q';

    public static final char CHAR_HIGH = '€';

    public static final double DOUBLE = 2.718281828459045d;

    public static final double DOUBLE_ONE = 1.0d;

    public static final float FLOAT = 1.5f;

    public static final float FLOAT_NEG = -3.25f;

    public static final int INT = 42;

    public static final int INT_BIG = Integer.MAX_VALUE;

    public static final int INT_NEG = -1;

    public static final long LONG = 1234567890123L;

    public static final long LONG_NEG = Long.MIN_VALUE;

    public static final short SHORT = (short) -32000;

    public static final String STRING = "static string value";

    public static final String STRING_UNICODE = "ünïcödé é 中文 🚀";

    public static final Object NOTHING = null;

    public static final String NULL_STRING = null;

    public static final int[] NOT_CONSTANT = new int[]{1, 2};

    public static final String COMPUTED = "static string value".toUpperCase();

    public static int MUTABLE = 5;

    public static int sum() {
        int i = "static string value".length() + 1912276213 + 1 + 2 + 1 + 81 - 32000 - 7;
        return i + (NOTHING != null ? 0 : 1) + NOT_CONSTANT.length + COMPUTED.length() + MUTABLE;
    }
}
