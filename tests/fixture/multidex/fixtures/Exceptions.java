package fixtures;

import java.io.IOException;

public class Exceptions {
    private final Object lock = new Object();

    private int counter;

    public static int catchAll(Runnable r) {
        try {
            r.run();
        } catch (Throwable t) {
            return 1;
        }
        return 0;
    }

    public static int catchInLoop(String[] xs) {
        int ok = 0;
        for (String x : xs) {
            int i;
            try {
                i = Integer.parseInt(x);
                ok += i;
            } catch (NumberFormatException e) {
            }
        }
        return ok;
    }

    public static Object catchReturnsException(String s) {
        Class<?> cls;
        try {
            cls = Class.forName(s);
        } catch (ClassNotFoundException e) {
            return e;
        }
        return cls;
    }

    public static int finallyBlock(int[] arr, int i) {
        int r;
        try {
            r = arr[i];
        } catch (Throwable e) {
            throw e;
        }
        r += 100;
        return r;
    }

    public static int finallyWithReturnInTry(int x) {
        if (x <= 0) {
            return 2;
        }
        return 1;
    }

    public static int multiCatch(String s) {
        int i;
        try {
            i = Integer.parseInt(s);
        } catch (NumberFormatException e) {
            return -1;
        } catch (NullPointerException e) {
            return -2;
        } catch (RuntimeException e) {
            return -3;
        }
        return i;
    }

    public static int multiCatchUnion(String s) {
        int i;
        try {
            i = Integer.parseInt(s) / s.length();
        } catch (NumberFormatException e) {
            return -1;
        } catch (ArithmeticException e) {
            return -1;
        }
        return i;
    }

    public static int nested(String a, String b) {
        int x;
        try {
            x = Integer.parseInt(a);
        } catch (NumberFormatException e) {
            return -2;
        }
        int i;
        try {
            i = x / Integer.parseInt(b);
        } catch (ArithmeticException e2) {
            return -1;
        } catch (NumberFormatException e) {
            return -2;
        }
        return i;
    }

    public static int nestedFinally(int[] a, int i) {
        int r = 0;
        label0: {
            try {
                try {
                    r = a[i];
                } catch (Throwable e) {
                    r = 0 + 1;
                    throw e;
                }
            } catch (ArrayIndexOutOfBoundsException e) {
                r = -1 + 10;
                break label0;
            } catch (Throwable e) {
                throw e;
            }
            r++;
            r += 10;
        }
        return r;
    }

    public static int rethrow(String s) {
        int i;
        try {
            i = Integer.parseInt(s);
        } catch (NumberFormatException e) {
            throw new IllegalArgumentException("bad: ".concat(s), e);
        }
        return i;
    }

    public static int rethrowSame(String s) throws IOException {
        try {
            if (s == null) {
                throw new IOException("null");
            }
            return s.length();
        } catch (IOException e) {
            throw e;
        }
    }

    public static String stackTrace() {
        try {
            throw new RuntimeException("trace");
        } catch (RuntimeException e) {
            StackTraceElement[] st = e.getStackTrace();
            return st.length <= 0 ? "" : st[0].getMethodName();
        }
    }

    public static synchronized int staticSynchronized(int x) {
        int i = x + 1;
        return i;
    }

    public static int synchronizedStaticBlock(Object o) {
        synchronized (Exceptions.class) {
            return o.hashCode();
        }
    }

    public static void throwsChecked() throws IOException {
        throw new IOException("io");
    }

    public static void throwsExplicit(boolean b) {
        if (b) {
            throw new IllegalStateException("explicit");
        }
    }

    public static int tryCatchFinally(String s) {
        int r;
        try {
            r = Integer.parseInt(s);
            r += 1000;
        } catch (NumberFormatException e) {
            r = -1 + 1000;
        } catch (Throwable e) {
            throw e;
        }
        return r;
    }

    public int synchronizedBlock() {
        synchronized (this.lock) {
            int i = this.counter + 1;
            this.counter = i;
            return i;
        }
    }

    public int synchronizedBlockWithThrow(int x) {
        synchronized (this) {
            if (x < 0) {
                throw new IllegalArgumentException("neg");
            }
            this.counter += x;
        }
        return this.counter;
    }

    public synchronized int synchronizedMethod() {
        int i = this.counter + 1;
        this.counter = i;
        return i;
    }
}
