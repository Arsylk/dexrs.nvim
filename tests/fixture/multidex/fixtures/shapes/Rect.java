package fixtures.shapes;

public class Rect extends Square {
    private final double width;

    public Rect(double side, double width) {
        super(side);
        this.width = width;
    }

    public double area() {
        return this.side * this.width;
    }
}
