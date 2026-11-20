package fixtures.shapes;

public class ShapeUser {
    public static double all() {
        Shape[] shapes = new Shape[]{new Circle(1.0d), new Square(2.0d), new Rect(2.0d, 3.0d)};
        double t = 0.0d;
        for (Shape shape : shapes) {
            t += shape.area();
        }
        return t;
    }

    public static String describeViaInterface(Shape s) {
        return s.describe();
    }

    public static int inheritedCorners(Rect r) {
        return r.corners();
    }

    public static String inheritedDescribe(Rect r) {
        return r.describe();
    }

    public static Shape pick(int k) {
        if (k == 0) {
            return new Circle(1.0d);
        }
        if (k != 1) {
            return new Rect(1.0d, 2.0d);
        }
        return new Square(1.0d);
    }

    public static double scaled(BaseShape b) {
        return b.scaled(2.0d);
    }

    public static double viaAbstract(BaseShape b) {
        return b.area();
    }

    public static double viaInterface(Shape s) {
        return s.area();
    }

    public static double viaRect(Rect r) {
        return r.area();
    }

    public static double viaSquare(Square s) {
        return s.area();
    }
}
