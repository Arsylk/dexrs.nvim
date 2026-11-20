package fixtures.shapes;

public class Square extends BaseShape {
    protected final double side;

    public Square(double side) {
        super("square");
        this.side = side;
    }

    public double area() {
        return this.side * this.side;
    }

    public int corners() {
        return 4;
    }

    public String describe() {
        return "square:".concat(this.name);
    }
}
