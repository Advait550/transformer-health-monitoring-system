%% 1. Load locked calibrated parameters (125 kVA basis)
DT_V3_Thermal_Parameters;

%% 2. Clean and sort CT
D = sortrows(CT, "DeviceTimeStamp");
D.OTI(D.OTI == 0 | D.OTI > 60) = NaN;
D.ATI(D.ATI == 0) = NaN;
valid = isfinite(D.KVA) & isfinite(D.OTI) & isfinite(D.ATI);
D = D(valid, :);

t_sec  = seconds(D.DeviceTimeStamp - D.DeviceTimeStamp(1));
dt     = diff(t_sec);
K_pu   = (D.KVA * 1000) / S_rated;               % Per-unit loading
P_cu   = P_cu_rated * (K_pu .^ 2);               % Copper loss [W]
P_core = repmat(P_core_rated, height(D), 1);     % Core loss [W]

%% 3. Run calibrated two-node thermal twin across full dataset
[T_oil_pred, T_wdg_est] = sim_two_node_full(R_oa, C_o, R_wo, C_w, ...
    dt, P_cu, P_core, D.ATI, D.OTI(1));

%% 4. Compute Digital Twin Health Indicators
Loading_pct    = K_pu * 100;
DeltaT_oil     = D.OTI - D.ATI;                  % Measured oil rise [C]
Residual_T     = D.OTI - T_oil_pred;             % Twin deviation [C]
Thermal_Margin = 98 - T_wdg_est;                 % Headroom to 98 C [C]
Aging_Rate     = 2 .^ ((T_wdg_est - 98) / 6);    % IEC 60076-7 relative aging

% Simple 0-100 baseline Health Score (penalizes overload, high hotspot, & residual)
pen_load = max(0, (Loading_pct - 80) * 1.0);
pen_temp = max(0, (T_wdg_est - 75) * 1.5);
pen_res  = max(0, (abs(Residual_T) - 3.0) * 5.0);
Health_Score = max(0, min(100, 100 - pen_load - pen_temp - pen_res));

%% 5. Assign physically grounded condition labels (priority order)
Condition = repmat("Normal", height(D), 1);
Condition(Loading_pct >= 80 & Loading_pct <= 100) = "High_Load";
Condition(Loading_pct > 100 | T_wdg_est >= 98)    = "Overload";
Condition(abs(Residual_T) >= 4.5)                 = "Thermal_Anomaly";

%% 6. Package, summarize, and export CSV for AI/ML training
AI_Dataset = table(D.DeviceTimeStamp, D.KVA, Loading_pct, D.ATI, D.OTI, ...
    P_cu, T_oil_pred, T_wdg_est, DeltaT_oil, Residual_T, ...
    Thermal_Margin, Aging_Rate, Health_Score, Condition, ...
    'VariableNames', {'Timestamp','KVA','Loading_pct','ATI','OTI_meas', ...
    'P_cu_W','T_oil_pred','T_wdg_est','DeltaT_oil','Residual_T', ...
    'Thermal_Margin','Aging_Rate','Health_Score','Condition'});

writetable(AI_Dataset, 'DT_V3_AI_Dataset.csv');
fprintf('\nSaved %d labeled records to DT_V3_AI_Dataset.csv\n', height(AI_Dataset));
disp(groupcounts(AI_Dataset, 'Condition'));
fprintf('Max Est. Winding Temp: %.2f C | Min Health Score: %.1f\n', ...
    max(T_wdg_est), min(Health_Score));

%% 7. Diagnostic 3-panel plot (first 14 days for clarity)
N_plot = min(1344, height(AI_Dataset));
figure('Name', 'Digital Twin Health Indicators', 'Color', 'w');

subplot(3,1,1);
plot(AI_Dataset.Timestamp(1:N_plot), AI_Dataset.OTI_meas(1:N_plot), 'LineWidth', 1); hold on;
plot(AI_Dataset.Timestamp(1:N_plot), AI_Dataset.T_oil_pred(1:N_plot), 'LineWidth', 1.2);
plot(AI_Dataset.Timestamp(1:N_plot), AI_Dataset.T_wdg_est(1:N_plot), '--', 'LineWidth', 1);
ylabel('Temp (°C)'); legend('OTI Measured', 'T_{oil} Twin', 'T_{winding} Est.');
title('Calibrated Thermal Twin vs. Field Measurements'); grid on;

subplot(3,1,2);
plot(AI_Dataset.Timestamp(1:N_plot), AI_Dataset.Residual_T(1:N_plot), 'k'); hold on;
yline(4.5, 'r--', '+4.5 °C Threshold'); yline(-4.5, 'r--', '-4.5 °C Threshold');
ylabel('Residual (°C)'); title('Digital Twin Deviation (OTI_{meas} - T_{oil,pred})'); grid on;

subplot(3,1,3);
plot(AI_Dataset.Timestamp(1:N_plot), AI_Dataset.Health_Score(1:N_plot), 'b', 'LineWidth', 1.2);
ylim([0 105]); ylabel('Health (0-100)'); xlabel('Timestamp');
title('Composite Transformer Health Score'); grid on;

%% --- Local Helper Function ---
function [To, Tw] = sim_two_node_full(R_oa, C_o, R_wo, C_w, dt, P_cu, P_core, T_amb, T_init)
M  = length(P_cu);
To = zeros(M, 1); Tw = zeros(M, 1);
To(1) = T_init;   Tw(1) = T_init + 5;
inv_Rwo = 1 / R_wo; inv_Roa = 1 / R_oa;
for k = 2:M
    h = max(dt(k-1), 1);
    a11 = C_w/h + inv_Rwo; a12 = -inv_Rwo;
    a21 = -inv_Rwo;        a22 = C_o/h + inv_Rwo + inv_Roa;
    b1  = (C_w/h)*Tw(k-1) + P_cu(k);
    b2  = (C_o/h)*To(k-1) + P_core(k) + T_amb(k)*inv_Roa;
    detA = a11*a22 - a12*a21;
    Tw(k) = (a22*b1 - a12*b2) / detA;
    To(k) = (a11*b2 - a21*b1) / detA;
end
end