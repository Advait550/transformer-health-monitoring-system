%% Transformer design basis (provisional 125 kVA ONAN)
S_rated = 125e3;            % VA
S_alternative = 160e3;      % VA (sensitivity case)
f = 50;                     % Hz

%% Initial thermal conditions [deg C]
T_ambient_initial = 25;
T_w0 = T_ambient_initial;
T_o0 = T_ambient_initial;

%% Provisional rated loss estimates [W] (typical 125 kVA class)
P_core_rated = 350;         % No-load (core) loss
P_cu_rated   = 2000;        % Full-load copper loss

%% Provisional thermal parameters (IEC 60076-7 ONAN starting basis)
dT_oil_rated = 50;          % Rated top-oil rise over ambient [deg C]
dT_wo_rated  = 20;          % Rated winding-to-oil gradient [deg C]
tau_oil      = 180 * 60;    % Oil thermal time constant [s] (3 hours)
tau_wdg      = 4 * 60;      % Winding thermal time constant [s] (4 min)

R_oa = dT_oil_rated / (P_core_rated + P_cu_rated);  % ~0.0213 deg C/W
R_wo = dT_wo_rated  / P_cu_rated;                   %  0.0100 deg C/W
C_o  = tau_oil / R_oa;                              % ~5.08e5 J/deg C
C_w  = tau_wdg / R_wo;                              %  2.40e4 J/deg C

%% Simulation settings
StopTime = 50000;           % ~5 * tau_oil to observe full steady state [s]