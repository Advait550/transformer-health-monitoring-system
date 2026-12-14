%% 1. Load provisional baseline parameters
DT_V3_Thermal_Parameters;

%% 2. Prepare full cleaned dataset (chronological, no shuffling)
D_cal = sortrows(CT, "DeviceTimeStamp");
D_cal.OTI(D_cal.OTI == 0 | D_cal.OTI > 60) = NaN;
D_cal.ATI(D_cal.ATI == 0) = NaN;
valid = isfinite(D_cal.KVA) & isfinite(D_cal.OTI) & isfinite(D_cal.ATI);
D_cal = D_cal(valid, :);

t_all   = seconds(D_cal.DeviceTimeStamp - D_cal.DeviceTimeStamp(1));
dt_all  = diff(t_all);
P_cu_all   = P_cu_rated * ((D_cal.KVA * 1000) / S_rated).^2;
P_core_all = repmat(P_core_rated, height(D_cal), 1);
T_amb_all  = D_cal.ATI;
OTI_all    = D_cal.OTI;

%% 3. Chronological 70% Train / 30% Test split
N = height(D_cal);
idx_split = floor(0.70 * N);

% Baseline (uncalibrated) evaluation
To_base = sim_two_node(R_oa, C_o, R_wo, C_w, dt_all, P_cu_all, P_core_all, T_amb_all, OTI_all(1));
rmse_base_tr = sqrt(mean((To_base(1:idx_split) - OTI_all(1:idx_split)).^2));
rmse_base_te = sqrt(mean((To_base(idx_split+1:end) - OTI_all(idx_split+1:end)).^2));

%% 4. Optimize R_oa and C_o on training split only (log-space keeps values positive)
x0 = log([R_oa, C_o]);
obj_fun = @(x) train_rmse(x, R_wo, C_w, dt_all(1:idx_split-1), ...
    P_cu_all(1:idx_split), P_core_all(1:idx_split), T_amb_all(1:idx_split), OTI_all(1:idx_split));

opts = optimset('Display', 'iter', 'MaxIter', 200, 'TolX', 1e-4, 'TolFun', 1e-4);
x_opt = fminsearch(obj_fun, x0, opts);

R_oa_cal = exp(x_opt(1));
C_o_cal  = exp(x_opt(2));
tau_oil_cal_min = (R_oa_cal * C_o_cal) / 60;

%% 5. Evaluate calibrated model on Train and unseen Test splits
To_cal = sim_two_node(R_oa_cal, C_o_cal, R_wo, C_w, dt_all, P_cu_all, P_core_all, T_amb_all, OTI_all(1));

rmse_cal_tr = sqrt(mean((To_cal(1:idx_split) - OTI_all(1:idx_split)).^2));
mae_cal_tr  = mean(abs(To_cal(1:idx_split) - OTI_all(1:idx_split)));
rmse_cal_te = sqrt(mean((To_cal(idx_split+1:end) - OTI_all(idx_split+1:end)).^2));
mae_cal_te  = mean(abs(To_cal(idx_split+1:end) - OTI_all(idx_split+1:end)));

fprintf('\n=== THERMAL CALIBRATION RESULTS (125 kVA BASIS) ===\n');
fprintf('Uncalibrated: R_oa = %.5f C/W, C_o = %.2e J/C (tau_oil = %.1f min)\n', R_oa, C_o, (R_oa*C_o)/60);
fprintf('Calibrated:   R_oa = %.5f C/W, C_o = %.2e J/C (tau_oil = %.1f min)\n', R_oa_cal, C_o_cal, tau_oil_cal_min);
fprintf('Train RMSE:   %.2f C  -->  %.2f C  (MAE = %.2f C)\n', rmse_base_tr, rmse_cal_tr, mae_cal_tr);
fprintf('Test  RMSE:   %.2f C  -->  %.2f C  (MAE = %.2f C)\n', rmse_base_te, rmse_cal_te, mae_cal_te);

%% 6. Push calibrated values to Base Workspace for Simulink replay
R_oa = R_oa_cal;
C_o  = C_o_cal;

%% --- Local Helper Functions ---
function err = train_rmse(x, R_wo, C_w, dt, P_cu, P_core, T_amb, OTI)
R_oa_try = exp(x(1));
C_o_try  = exp(x(2));
To_pred  = sim_two_node(R_oa_try, C_o_try, R_wo, C_w, dt, P_cu, P_core, T_amb, OTI(1));
err = sqrt(mean((To_pred - OTI).^2));
end

function To = sim_two_node(R_oa, C_o, R_wo, C_w, dt, P_cu, P_core, T_amb, T_init)
M  = length(P_cu);
To = zeros(M, 1);
Tw = zeros(M, 1);
To(1) = T_init;
Tw(1) = T_init + 5;
inv_Rwo = 1 / R_wo;
inv_Roa = 1 / R_oa;

for k = 2:M
    h = max(dt(k-1), 1);
    a11 = C_w/h + inv_Rwo;
    a12 = -inv_Rwo;
    a21 = -inv_Rwo;
    a22 = C_o/h + inv_Rwo + inv_Roa;
    b1  = (C_w/h)*Tw(k-1) + P_cu(k);
    b2  = (C_o/h)*To(k-1) + P_core(k) + T_amb(k)*inv_Roa;
    detA = a11*a22 - a12*a21;
    Tw(k) = (a22*b1 - a12*b2) / detA;
    To(k) = (a11*b2 - a21*b1) / detA;
end
end