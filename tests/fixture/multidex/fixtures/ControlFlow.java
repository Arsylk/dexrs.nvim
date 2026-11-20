package fixtures;

public class ControlFlow {
    public static int earlyReturns(int x) {
        if (x == 1) {
            return 10;
        }
        if (x == 2) {
            return 20;
        }
        if (x <= 100) {
            return 0;
        }
        if (x <= 1000) {
            return 100;
        }
        return 1000;
    }

    public static void emptyLoop(int n) {
        for (int i = 0; i < n; i++) {
        }
    }

    public static long goto16(int n) {
        long acc = 1L;
        for (int i = 0; i < n; i++) {
            acc = 31L * acc + (long) i;
            acc ^= acc >>> 13;
            acc = 17L * acc + (long) (0x5BD1E995 ^ i);
            acc += acc << 7;
            acc ^= acc >>> 11;
            acc = 13L * acc + (long) (i * 3);
            acc ^= acc << 5;
            acc = 7L * acc - (long) (0x1234567 ^ i);
            acc += acc >>> 3;
            acc ^= acc << 17;
            acc = 101L * acc + (long) (i ^ 0x7FED);
            acc -= acc >>> 19;
            acc ^= acc << 2;
            acc = 3L * acc + (long) (0xABCDEF ^ i);
            acc += acc >>> 29;
            acc ^= acc << 9;
            acc = 11L * acc + (long) (1000003 * i);
            acc -= acc >>> 23;
            acc ^= acc << 13;
            acc = 41L * acc + (long) (0x1F1F1F ^ i);
        }
        return acc;
    }

    public static int infiniteLoopWithBreak(int x) {
        int n = 0;
        do {
            n++;
        } while (n <= x);
        return n;
    }

    public static int labeledBreak(int[][] m, int target) {
        int found = -1;
        int i = 0;
        int j;
        label2: while (i < m.length) {
            for (j = 0; j < m[i].length; j++) {
                if (m[i][j] == target) {
                    found = i * 1000 + j;
                    break label2;
                }
                if (m[i][j] < 0) {
                    break;
                }
            }
            i++;
        }
        return found;
    }

    public static int loops(int n) {
        int acc = 0;
        for (int i = 0; i < n; i++) {
            acc += i;
        }
        for (int j = n; j > 0; j--) {
            acc ^= j;
        }
        do {
            acc++;
        } while (acc % 7 != 0);
        return acc;
    }

    public static void noop() {
    }

    public static boolean shortCircuit(int a, int b, Object o) {
        return !((a <= 0 || b <= 0) && (o == null || a == b) && (a != 0 || o != null));
    }

    public static int ternaryChain(int x) {
        int i = x >= 0 ? (x != 0 ? (x >= 10 ? (x >= 100 ? 3 : 2) : 1) : 0) : -1;
        return i;
    }

    public static int unreachableAfterThrow(int x) {
        if (x > 0) {
            throw new RuntimeException();
        }
        return x;
    }
}
