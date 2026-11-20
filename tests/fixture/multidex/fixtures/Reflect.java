package fixtures;

import java.lang.reflect.Field;
import java.lang.reflect.Method;

public class Reflect {
    public static final String TARGET_NAME = "fixtures.Target";

    public static Object call() throws Exception {
        Class<?> c = Class.forName("fixtures.Target");
        Method m = c.getDeclaredMethod("secret", new Class[0]);
        m.setAccessible(true);
        return m.invoke(c.getDeclaredConstructor(new Class[0]).newInstance(new Object[0]), new Object[0]);
    }

    public static Object callWithArgs() throws Exception {
        Class<?> c = Class.forName("fixtures.Target");
        Method m = c.getDeclaredMethod("add", new Class[]{int.class, int.class});
        Integer num = 1;
        Integer num2 = 2;
        return m.invoke(null, new Object[]{num, num2});
    }

    public static Object fieldValue(Object target) throws Exception {
        Field f = Class.forName("fixtures.Target").getDeclaredField("hidden");
        f.setAccessible(true);
        return f.get(target);
    }

    public static Class<?> loadByLoader(String name) throws Exception {
        return Class.forName(name, true, Reflect.class.getClassLoader());
    }

    public static Object viaClassLiteral() throws Exception {
        return Target.class.getMethod("visible", new Class[0]).invoke(new Target(), new Object[0]);
    }
}
