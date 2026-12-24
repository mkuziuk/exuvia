using System;
using System.Drawing;
using System.Windows.Forms;

namespace MaclabFixture;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        Application.Run(new FixtureForm());
    }
}

internal sealed class FixtureForm : Form
{
    private readonly Label statusLabel;
    private readonly TextBox input;

    internal FixtureForm()
    {
        Name = "fixture-window";
        AccessibleName = "Maclab Fixture";
        Text = "Maclab Fixture";
        StartPosition = FormStartPosition.CenterScreen;
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        MinimizeBox = false;
        ClientSize = new Size(520, 220);
        AutoScaleMode = AutoScaleMode.None;
        Font = new Font("Segoe UI", 9F, FontStyle.Regular, GraphicsUnit.Point);

        statusLabel = new Label
        {
            Name = "fixture-status",
            Text = "maclab fixture ready",
            Location = new Point(32, 28),
            Size = new Size(456, 28),
            TextAlign = ContentAlignment.MiddleLeft,
            TabIndex = 0
        };

        var inputLabel = new Label
        {
            Name = "fixture-input-label",
            Text = "Test value",
            Location = new Point(32, 74),
            Size = new Size(100, 24),
            TextAlign = ContentAlignment.MiddleLeft,
            TabIndex = 1
        };

        input = new TextBox
        {
            Name = "fixture-input",
            AccessibleName = "Fixture input",
            AccessibleDescription = "Editable value used by the Change state button",
            Location = new Point(136, 72),
            Size = new Size(352, 23),
            TabIndex = 2
        };

        var changeState = new Button
        {
            Name = "fixture-change-state",
            AccessibleName = "Change state",
            Text = "Change state",
            Location = new Point(368, 132),
            Size = new Size(120, 32),
            TabIndex = 3,
            UseVisualStyleBackColor = true
        };
        changeState.Click += ChangeState;

        AcceptButton = changeState;
        Controls.Add(statusLabel);
        Controls.Add(inputLabel);
        Controls.Add(input);
        Controls.Add(changeState);
        Shown += (_, _) => input.Focus();
    }

    private void ChangeState(object? sender, EventArgs args)
    {
        statusLabel.Text = "maclab fixture changed: " + input.Text;
    }
}
