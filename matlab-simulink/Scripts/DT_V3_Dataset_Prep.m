%% 1. Load provisional parameters first
DT_V3_Thermal_Parameters;

%% 2. Clean and sort CT (same screening rules as lag analysis)
D_cal = sortrows(CT, "DeviceTimeStamp");
D_cal.OTI(D_cal.OTI == 0 | D_cal.OTI > 60) = NaN;
D_cal.ATI(D_cal.ATI == 0) = NaN;

% Keep rows with valid KVA, OTI, and ATI
valid = isfinite(D_cal.KVA) & isfinite(D_cal.OTI) & isfinite(D_cal.ATI);
D_cal = D_cal(valid, :);

% Take a clean 7-day window first (672 samples at 15-min intervals) for fast testing
N_win = min(672, height(D_cal));
D_win = D_cal(1:N_win, :);

%% 3. Build elapsed time vector [seconds] and loss inputs [W]
t_sec = seconds(D_win.DeviceTimeStamp - D_win.DeviceTimeStamp(1));
load_ratio = (D_win.KVA * 1000) / S_rated;      % S(t) / S_rated
P_cu_vec   = P_cu_rated * (load_ratio .^ 2);    % Copper loss scales with load^2
P_core_vec = repmat(P_core_rated, N_win, 1);    % Constant core loss

%% 4. Package as Simulink timeseries objects
P_cu_in  = timeseries(P_cu_vec, t_sec);
P_core_in = timeseries(P_core_vec, t_sec);
T_amb_in = timeseries(D_win.ATI, t_sec);
OTI_meas = timeseries(D_win.OTI, t_sec);

%% 5. Match initial conditions and StopTime to the dataset window
T_o0     = D_win.OTI(1);        % Start oil at first measured OTI
T_w0     = D_win.OTI(1) + 5;    % Provisional initial winding offset
StopTime = t_sec(end);

fprintf("Prepared %d samples (%.1f hours). Initial OTI = %.1f C\n", ...
    N_win, StopTime/3600, T_o0);